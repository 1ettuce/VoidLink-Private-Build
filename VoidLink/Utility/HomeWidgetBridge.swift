//
//  HomeWidgetBridge.swift
//  Keeps the home-screen widget up to date and receives its "connect" taps.
//

import CoreImage
import CoreVideo
import ImageIO
import UIKit
import WidgetKit

@objcMembers
final class HomeWidgetBridge: NSObject {
    static let connectRequestedNotification = NSNotification.Name("VoidLinkWidgetConnectRequested")

    // MARK: Taps

    // Main thread only. A tap that could not be served within this time is forgotten,
    // so that it never starts a stream the user no longer expects.
    private static let requestLifetime: TimeInterval = 20
    private static var requestedAt: Date?

    private static let scheme: String = {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let type = types?.first { $0["CFBundleURLName"] as? String == "com.voidlink.deeplink" }
        return (type?["CFBundleURLSchemes"] as? [String])?.first?.lowercased() ?? "voidlinkwild"
    }()

    @objc(canHandleURL:)
    static func canHandle(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == "connect"
    }

    static func requestConnect() {
        requestedAt = Date()
        NotificationCenter.default.post(name: connectRequestedNotification, object: nil)
    }

    static func clearRequest() { requestedAt = nil }

    /// Seconds since the tap, or -1 when there is nothing to do.
    static func pendingRequestAge() -> TimeInterval {
        guard let requestedAt else { return -1 }
        let age = Date().timeIntervalSince(requestedAt)
        guard age >= 0, age < requestLifetime else {
            self.requestedAt = nil
            return -1
        }
        return age
    }

    // MARK: State

    private static let queue = DispatchQueue(label: "com.voidlink.home-widget", qos: .userInitiated)
    // Confined to `queue`.
    private static var state: WidgetPCState?
    private static var frameSavedAt = Date.distantPast
    private static let imageContext = CIContext(options: [.cacheIntermediates: false])

    /// status: 0 checking, 1 offline, 2 online.
    @objc(updateWithUUID:probeURLs:status:sessionRunning:)
    static func update(uuid: String, probeURLs: [String], status: Int, sessionRunning: Bool) {
        queue.async {
            var next = state ?? WidgetStore.loadState() ?? WidgetPCState()
            let previous = next
            if next.uniqueID != uuid { next.leftAt = nil }
            next.scheme = scheme
            next.uniqueID = uuid
            next.probeURLs = probeURLs
            if status != 0 { next.online = status == 2 }
            // Right after a stream the host list still holds the value from before it.
            if status == 2, sessionRunning || Date().timeIntervalSince(frameSavedAt) > 8 {
                next.sessionRunning = sessionRunning
            }
            store(next, replacing: previous)
        }
    }

    static func sessionDidEnd() {
        queue.async {
            guard let previous = state ?? WidgetStore.loadState() else { return }
            var next = previous
            next.sessionRunning = false
            frameSavedAt = .distantPast
            store(next, replacing: previous)
        }
    }

    /// Stores the picture the user last saw. Called while the app is still in the foreground.
    @objc(saveFrame:)
    static func saveFrame(_ pixelBuffer: CVPixelBuffer) {
        var task = UIBackgroundTaskIdentifier.invalid
        let finish = {
            DispatchQueue.main.async {
                guard task != .invalid else { return }
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
        }
        task = UIApplication.shared.beginBackgroundTask(expirationHandler: finish)
        queue.async {
            defer { finish() }
            guard let jpeg = autoreleasepool(invoking: { jpegData(pixelBuffer) }), WidgetStore.saveFrame(jpeg) else { return }
            let previous = state ?? WidgetStore.loadState() ?? WidgetPCState()
            var next = previous
            next.scheme = scheme
            next.online = true
            next.sessionRunning = true
            next.leftAt = Date()
            frameSavedAt = Date()
            store(next, replacing: previous)
        }
    }

    private static func store(_ next: WidgetPCState, replacing previous: WidgetPCState) {
        guard next != previous || state == nil else { return }
        var next = next
        let visible = next.online != previous.online || next.sessionRunning != previous.sessionRunning ||
            next.leftAt != previous.leftAt || next.uniqueID != previous.uniqueID
        if visible { next.changedAt = Date() }
        guard WidgetStore.save(next) else { return }
        state = next
        if visible { WidgetCenter.shared.reloadAllTimelines() }
    }

    private static func jpegData(_ pixelBuffer: CVPixelBuffer) -> Data? {
        var options: [CIImageOption: Any] = [:]
        if #available(iOS 14.1, *) { options[.toneMapHDRtoSDR] = true }
        let source = CIImage(cvPixelBuffer: pixelBuffer, options: options)
        guard source.extent.width > 0, source.extent.height > 0,
              let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        // Enough for a medium widget at 3x; larger pictures only cost widget memory.
        let scale = min(1, 1000 / source.extent.width)
        let image = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return imageContext.jpegRepresentation(of: image, colorSpace: sRGB, options: [quality: 0.8])
    }
}
