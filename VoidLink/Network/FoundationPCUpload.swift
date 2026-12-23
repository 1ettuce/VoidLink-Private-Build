//
//  FoundationPCUpload.swift
//  VoidLink
//

#if canImport(UIKit) && !os(tvOS)
import Foundation
import UIKit
import UniformTypeIdentifiers

/// One explicit paste or selection. Only the user-selected representations are read.
/// The receiver saves regular files under Downloads/VoidLink, never opens a URL,
/// and acknowledges a file only after its non-replacing rename succeeds.
final class FSPhoneUpload {
    enum Source {
        case document(URL)
        case provider(NSItemProvider, photo: Bool)
    }
    private struct File {
        let url: URL
        let name: String
        let size: UInt64
    }
    private struct Ack: Decodable {
        let id: String
        let seq: Int
        let ok: Bool
    }
    private struct Blob: Decodable {
        let id: String
        let size: Int
    }
    private static let chunk = 2 * 1024 * 1024
    private let http: FSClipboardHTTP
    private let work: DispatchQueue
    private let directory: URL
    private let sources: [Source]
    private let cancellation = FSClipboardCancellation()
    private var loading: Progress?
    private var files: [File] = []
    private var strings: [String] = []
    private var sourceIndex = 0
    private var fileIndex = 0
    private var offset: UInt64 = 0
    private var total: UInt64 = 0
    private var completed: UInt64 = 0
    private var sessionID: String?
    private var seq = -1
    private var pending = 0
    private var timeout: DispatchWorkItem?
    private var ended = false

    var sendControl: ((Data) throws -> Void)?
    var sendText: ((String, @escaping (Bool) -> Void) -> Void)?
    var update: ((UInt64, UInt64, String) -> Void)?
    var finished: ((Error?, Bool) -> Void)?

    init(sources: [Source], http: FSClipboardHTTP, work: DispatchQueue, root: URL) {
        self.sources = sources
        self.http = http
        self.work = work
        self.directory = root.appendingPathComponent("upload-\(UUID().uuidString)", isDirectory: true)
    }

    func start() {
        guard (1...10000).contains(sources.count) else { failInput(); return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            prepareNext()
        } catch { finish(error) }
    }

    private func failInput() {
        finish(FSClipboardError.invalid("Choose a photo or file, or copy a link or text first.".localized))
    }

    private func prepareNext() {
        guard !ended else { return }
        loading = nil
        guard sourceIndex < sources.count else {
            if files.isEmpty { sendStrings() } else { requestReceiver() }
            return
        }
        let source = sources[sourceIndex]
        sourceIndex += 1
        switch source {
        case .document(let url):
            stageDocument(url, fromPasteboard: false)
        case .provider(let provider, let photo):
            let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
            let has: (UTType) -> Bool = { provider.hasItemConformingToTypeIdentifier($0.identifier) }
            if !photo, has(.pdf) {
                loadFile(provider, type: .pdf)
            } else if !photo, has(.url), !has(.fileURL) {
                // Safari may include a thumbnail and styled text alongside the URL.
                loadURL(provider, file: false)
            } else if let image = types.first(where: { $0.conforms(to: .image) && $0.preferredFilenameExtension != nil }) {
                loadFile(provider, type: image)
            } else if provider.canLoadObject(ofClass: UIImage.self) {
                loadBitmap(provider)
            } else if !photo, has(.fileURL) {
                loadURL(provider, file: true)
            } else if !photo, provider.canLoadObject(ofClass: NSString.self) {
                loading = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                    let string = object as? String
                    DispatchQueue.main.async { self?.appendText(string) }
                }
            } else if let type = types.first(where: { $0.conforms(to: .data) && $0.preferredFilenameExtension != nil }) {
                loadFile(provider, type: type)
            } else { failInput() }
        }
    }

    private func appendText(_ string: String?) {
        guard !ended else { return }
        guard let string, !string.isEmpty, !string.contains("\0"),
              !string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("file:") else {
            failInput(); return
        }
        strings.append(string)
        prepareNext()
    }

    private func loadURL(_ provider: NSItemProvider, file: Bool) {
        let type = file ? UTType.fileURL : UTType.url
        // Unlike loadObject and loadFileRepresentation, loadItem returns no Progress.
        provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { [weak self] item, _ in
            let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                ?? (item as? String).flatMap { URL(string: $0) }
            DispatchQueue.main.async {
                guard let self, !self.ended else { return }
                guard let url, file == url.isFileURL else { self.failInput(); return }
                if file { self.stageDocument(url, fromPasteboard: true) }
                else { self.appendText(url.absoluteString) }
            }
        }
    }

    private func stageDocument(_ url: URL, fromPasteboard: Bool) {
        work.async { [self] in
            let result = Result<File, Error> {
                try cancellation.check()
                guard url.isFileURL else { throw FSClipboardError.invalid("Unsupported file") }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // A pasted file: URL alone is not permission to read an app-private path.
                if fromPasteboard && !scoped {
                    throw FSClipboardError.invalid("Select this file using Choose Files.".localized)
                }
                var error: NSError?
                var copy: Result<File, Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { file in
                    copy = Result { try self.stage(file, name: url.lastPathComponent) }
                }
                if let error { throw error }
                guard let copy else { throw FSClipboardError.invalid("Unable to prepare file") }
                return try copy.get()
            }
            DispatchQueue.main.async { self.prepared(result) }
        }
    }

    private func loadFile(_ provider: NSItemProvider, type: UTType) {
        let ext = type.preferredFilenameExtension
        let suggested = ((provider.suggestedName ?? "") as NSString).lastPathComponent
        let base = suggested.isEmpty ? "iPhone-\(sourceIndex)" : suggested
        let suffix = (base as NSString).pathExtension
        let displayName: String
        if let ext, suffix.isEmpty { displayName = base + "." + ext }
        else if let ext, type.conforms(to: .image), UTType(filenameExtension: suffix) != type {
            displayName = (base as NSString).deletingPathExtension + "." + ext
        } else { displayName = base }
        loading = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, error in
            guard let self else { return }
            if url == nil, type.conforms(to: .image), provider.canLoadObject(ofClass: UIImage.self) {
                DispatchQueue.main.async { if !self.ended { self.loadBitmap(provider) } }
                return
            }
            // This URL becomes invalid as soon as the provider callback returns.
            let result = Result<File, Error> {
                guard let url else { throw error ?? FSClipboardError.invalid("Unable to prepare file") }
                return try self.stage(url, name: displayName)
            }
            DispatchQueue.main.async { self.prepared(result) }
        }
    }

    // A copied screenshot may only advertise an in-memory image, not a file.
    private func loadBitmap(_ provider: NSItemProvider) {
        let name = "iPhone-\(sourceIndex).png"
        loading = provider.loadObject(ofClass: UIImage.self) { [weak self] item, _ in
            guard let self else { return }
            self.work.async {
                let result = Result<File, Error> {
                    try self.cancellation.check()
                    guard let image = item as? UIImage,
                          image.size.width * image.scale * image.size.height * image.scale <= 48 * 1024 * 1024,
                          let png = image.pngData() else { throw FSClipboardError.invalid("Unable to prepare file") }
                    let url = self.directory.appendingPathComponent(UUID().uuidString)
                    try png.write(to: url, options: .withoutOverwriting)
                    return File(url: url, name: name, size: UInt64(png.count))
                }
                DispatchQueue.main.async { self.prepared(result) }
            }
        }
    }

    private func stage(_ source: URL, name: String) throws -> File {
        try cancellation.check()
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw FSClipboardError.invalid("Unsupported file")
        }
        let safeName = name.components(separatedBy: CharacterSet(charactersIn: "\\/:*?\"<>|")).joined(separator: "_")
        try FSClipboardWire.validatePath(safeName)
        let url = directory.appendingPathComponent(UUID().uuidString)
        // Separate staging names also handle several photos sharing a suggested name.
        try FileManager.default.copyItem(at: source, to: url)
        try cancellation.check()
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size >= 0 else {
            throw FSClipboardError.invalid("Unable to prepare file")
        }
        return File(url: url, name: safeName, size: UInt64(size))
    }

    private func prepared(_ result: Result<File, Error>) {
        guard !ended else { return }
        do {
            let file = try result.get()
            guard file.size <= FSClipboardWire.maxJSONInteger - total else {
                throw FSClipboardError.invalid("File is too large")
            }
            total += file.size
            files.append(file)
            prepareNext()
        } catch { finish(error) }
    }

    private func sendStrings() {
        guard !strings.isEmpty else { finish(nil); return }
        guard let sendText else { failInput(); return }
        sendText(strings.joined(separator: "\n")) { [weak self] ok in
            self?.finish(ok ? nil : FSClipboardError.invalid("Could not send text to the PC.".localized))
        }
    }

    // The desktop starts a short-lived local receiver only for this explicit request.
    // Its first packet binds this batch to an unpredictable ID and the current stream.
    private func requestReceiver() {
        update?(total, 0, "Waiting for the PC…".localized)
        waitForAck()
        let query = [URLQueryItem(name: "cmdId", value: "VLfile0001")]
        http.transfer(path: "/supercmd", queryItems: query, limit: 16384, category: .phoneUpload) { [weak self] result in
            if case .success(let file) = result { try? FileManager.default.removeItem(at: file) }
            guard let self, !self.ended, self.sessionID == nil else { return }
            if case .failure(let error) = result { self.finish(error) }
        }
    }

    private func waitForAck() {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.finish(FSClipboardError.invalid("The PC did not confirm the transfer. Check Downloads before retrying.".localized))
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    func receive(_ data: Data) {
        guard !ended, timeout != nil, let ack = try? JSONDecoder().decode(Ack.self, from: data),
              ack.seq == seq, FSClipboardWire.matches(ack.id, "^[a-f0-9]{32}$"),
              (sessionID == nil ? seq == -1 : sessionID == ack.id) else { return }
        timeout?.cancel()
        timeout = nil
        guard ack.ok else {
            finish(FSClipboardError.invalid("The PC could not save the file. Check its name and free space.".localized))
            return
        }
        if seq == -1 {
            sessionID = ack.id
        } else {
            completed += UInt64(pending)
            offset += UInt64(pending)
            if offset == files[fileIndex].size { fileIndex += 1; offset = 0 }
        }
        seq += 1
        if fileIndex == files.count { sendStrings(); return }
        nextChunk()
    }

    private func nextChunk() {
        let file = files[fileIndex]
        let position = offset
        let count = Int(min(UInt64(Self.chunk), file.size - position))
        pending = count
        update?(total, completed, file.name)
        if count == 0 { announce(blob: nil); return }
        work.async { [self] in
            let result = Result<Data, Error> {
                try cancellation.check()
                let handle = try FileHandle(forReadingFrom: file.url)
                defer { try? handle.close() }
                try handle.seek(toOffset: position)
                guard let data = try handle.read(upToCount: count), data.count == count else {
                    throw FSClipboardError.invalid("Unable to prepare file")
                }
                return data
            }
            DispatchQueue.main.async {
                guard !self.ended else { return }
                do { self.upload(try result.get(), name: file.name) }
                catch { self.finish(error) }
            }
        }
    }

    private func upload(_ data: Data, name: String) {
        let current = seq
        http.transfer(path: "/api/v1/clipboard/blob", body: data,
                      headers: ["X-Clipboard-Mime": "application/vnd.voidlink.upload"],
                      limit: 16384, category: .phoneUpload,
                      progress: { [weak self] _, sent in
            guard let self, !self.ended, current == self.seq else { return }
            let progress = min(self.pending, max(0, Int(sent)))
            self.update?(self.total, self.completed + UInt64(progress), name)
        }) { [weak self] result in
            do {
                let url = try result.get()
                defer { try? FileManager.default.removeItem(at: url) }
                guard let self, !self.ended, current == self.seq else { return }
                let blob = try JSONDecoder().decode(Blob.self, from: Data(contentsOf: url))
                guard UUID(uuidString: blob.id) != nil, blob.size == self.pending else {
                    throw FSClipboardError.invalid("Invalid clipboard blob")
                }
                self.announce(blob: blob.id)
            } catch { self?.finish(error) }
        }
    }

    private func announce(blob: String?) {
        guard let sessionID, let sendControl else { failInput(); return }
        let file = files[fileIndex]
        var packet: [String: Any] = ["id": sessionID, "seq": seq, "name": file.name,
            "offset": offset, "size": file.size, "count": pending,
            "last": fileIndex + 1 == files.count && offset + UInt64(pending) == file.size]
        if let blob { packet["blob"] = blob }
        do {
            try sendControl(JSONSerialization.data(withJSONObject: packet))
            waitForAck()
        } catch { finish(error) }
    }

    func cancel() {
        guard !ended else { return }
        if let sessionID {
            let packet: [String: Any] = ["id": sessionID, "seq": seq, "cancel": true]
            if let data = try? JSONSerialization.data(withJSONObject: packet) { try? sendControl?(data) }
        }
        finished = nil
        finish(FSClipboardError.invalid("Transfer cancelled"))
    }

    private func finish(_ error: Error?) {
        guard !ended else { return }
        ended = true
        timeout?.cancel(); timeout = nil
        cancellation.cancel()
        loading?.cancel(); loading = nil
        http.cancelTransfers(category: .phoneUpload)
        let discard = directory
        work.async { try? FileManager.default.removeItem(at: discard) }
        finished?(error, !files.isEmpty)
    }
}
#endif
