//
//  VoidLinkWidget.swift
//  Home screen, lock screen and Control Center entry points to the one PC this phone uses.
//

import AppIntents
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import WidgetKit

// MARK: Options (long-press the widget, then Edit)

enum WidgetDesign: String, AppEnum {
    case round, center, band

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "디자인"
    static let caseDisplayRepresentations: [WidgetDesign: DisplayRepresentation] = [
        .round: "A. 둥근 버튼",
        .center: "B. 가운데 큰 버튼",
        .band: "C. 아래쪽 흐려짐",
    ]
}

enum WidgetGlass: String, AppEnum {
    case drawn, system

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "유리"
    static let caseDisplayRepresentations: [WidgetGlass: DisplayRepresentation] = [
        .drawn: "직접 그린 유리",
        .system: "iOS 기본 유리",
    ]
}

struct WidgetOptions: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "내 PC"

    @Parameter(title: "디자인", default: .round)
    var design: WidgetDesign

    @Parameter(title: "유리 (A, B)", default: .drawn)
    var glass: WidgetGlass

    @Parameter(title: "마지막 화면 흐리게", default: false)
    var blurLastScreen: Bool
}

// MARK: PC status

enum PCStatus { case unknown, on, off, session }

private enum PCProbe {
    private static let workedKey = "probeWorked"

    static func status(_ state: WidgetPCState?, hasFrame: Bool) async -> PCStatus {
        guard let state else { return .unknown }
        let saved: PCStatus = !state.online ? .off : (state.sessionRunning && hasFrame ? .session : .on)
        // The app has just talked to the PC, so its answer is the best one.
        let age = Date().timeIntervalSince(state.changedAt)
        if age >= 0, age < 60 { return saved }
        if let running = await sessionRunning(state) {
            UserDefaults.standard.set(true, forKey: workedKey)
            return running && hasFrame ? .session : .on
        }
        // No answer means "off" only if this widget has been able to reach the PC before.
        // iOS may not let it use the local network at all.
        return UserDefaults.standard.bool(forKey: workedKey) ? .off : saved
    }

    /// nil when no address answers as this PC.
    private static func sessionRunning(_ state: WidgetPCState) async -> Bool? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: Bool?.self) { group in
            for url in state.probeURLs.compactMap(URL.init(string:)) {
                group.addTask {
                    guard let (data, _) = try? await session.data(from: url),
                          let xml = String(data: data, encoding: .utf8),
                          value("uniqueid", in: xml)?.caseInsensitiveCompare(state.uniqueID) == .orderedSame else { return nil }
                    return (value("currentgame", in: xml) ?? "0") != "0"
                }
            }
            for await answer in group {
                if let answer {
                    group.cancelAll()
                    return answer
                }
            }
            return nil
        }
    }

    private static func value(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex) else { return nil }
        return xml[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: Pictures

/// All pictures are prepared here, because a widget view is archived and cannot blur what is behind it.
private enum WidgetArt {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static let roundDiameter: CGFloat = 56
    static let roundMargin: CGFloat = 12
    static let centerDiameter: CGFloat = 68

    static func buttonFrame(_ design: WidgetDesign, in size: CGSize) -> CGRect? {
        switch design {
        case .round:
            let d = roundDiameter
            return CGRect(x: size.width - roundMargin - d, y: size.height - roundMargin - d, width: d, height: d)
        case .center:
            let d = centerDiameter
            return CGRect(x: (size.width - d) / 2, y: size.height * 0.44 - d / 2, width: d, height: d)
        case .band:
            return nil
        }
    }

    static func desk(on: Bool, wide: Bool) -> UIImage? {
        let name = (on ? "desk-on" : "desk-off") + (wide ? "-wide" : "")
        return Bundle.main.url(forResource: name, withExtension: "jpg").flatMap { UIImage(contentsOfFile: $0.path) }
    }

    static func make(_ picture: UIImage?, size: CGSize, design: WidgetDesign, blurred: Bool) -> (background: UIImage, glass: UIImage?) {
        let bounds = CGRect(origin: .zero, size: size)
        var base = render(size) { _ in
            UIColor(red: 0.08, green: 0.1, blue: 0.2, alpha: 1).setFill()
            UIRectFill(bounds)
            guard let picture, picture.size.width > 0, picture.size.height > 0 else { return }
            let scale = max(size.width / picture.size.width, size.height / picture.size.height)
            let fitted = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
            picture.draw(in: CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                                    width: fitted.width, height: fitted.height))
        }
        if blurred { base = blur(base, radius: 9, saturation: 1.1) }

        if design == .band {
            let soft = blur(base, radius: 9, saturation: 1.5)
            let top = size.height - 84
            let result = render(size) { cg in
                base.draw(in: bounds)
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
                soft.draw(in: bounds)
                UIColor(red: 0.03, green: 0.05, blue: 0.11, alpha: 0.36).setFill()
                UIRectFillUsingBlendMode(bounds, .normal)
                cg.setBlendMode(.destinationIn)
                gradient(cg, from: top, to: top + 40, colors: [UIColor.black.withAlphaComponent(0), .black], locations: [0, 1])
                cg.endTransparencyLayer()
            }
            return (result, nil)
        }

        // Darken only the part behind the text.
        let shaded = render(size) { cg in
            base.draw(in: bounds)
            let shade = { (alpha: CGFloat) in UIColor(red: 0.02, green: 0.03, blue: 0.08, alpha: alpha) }
            gradient(cg, from: size.height * 0.36, to: size.height, colors: [shade(0), shade(0.62), shade(0.86)], locations: [0, 0.48, 1])
        }
        guard let frame = buttonFrame(design, in: size) else { return (shaded, nil) }
        // A slightly magnified, softened copy of what lies under the button reads as a lens.
        let soft = blur(shaded, radius: 4, saturation: 1.7, brightness: 0.05)
        let zoom: CGFloat = 1.15
        let glass = render(frame.size) { _ in
            soft.draw(in: CGRect(x: frame.width / 2 - frame.midX * zoom, y: frame.height / 2 - frame.midY * zoom,
                                 width: size.width * zoom, height: size.height * zoom))
        }
        return (shaded, glass)
    }

    private static func render(_ size: CGSize, _ draw: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { draw($0.cgContext) }
    }

    /// Vertical gradient that keeps its end colors beyond both ends.
    private static func gradient(_ cg: CGContext, from top: CGFloat, to bottom: CGFloat, colors: [UIColor], locations: [CGFloat]) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray,
                                        locations: locations) else { return }
        cg.drawLinearGradient(gradient, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom),
                              options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private static func blur(_ image: UIImage, radius: CGFloat, saturation: Float, brightness: Float = 0) -> UIImage {
        guard let input = CIImage(image: image) else { return image }
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = input.clampedToExtent()
        blur.radius = Float(radius * image.scale)
        let color = CIFilter.colorControls()
        color.inputImage = blur.outputImage
        color.saturation = saturation
        color.brightness = brightness
        color.contrast = 1
        guard let output = color.outputImage, let result = context.createCGImage(output, from: input.extent) else { return image }
        return UIImage(cgImage: result, scale: image.scale, orientation: .up)
    }
}

// MARK: Timeline

struct PCEntry: TimelineEntry {
    var date = Date()
    var status = PCStatus.on
    var leftAt: Date?
    var url: URL?
    var design = WidgetDesign.round
    var glassStyle = WidgetGlass.drawn
    var background: UIImage?
    var glass: UIImage?
}

struct PCProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> PCEntry { PCEntry() }

    func snapshot(for configuration: WidgetOptions, in context: Context) async -> PCEntry {
        // The widget gallery always shows the desk, never the contents of the PC.
        await makeEntry(configuration, context, preview: context.isPreview)
    }

    func timeline(for configuration: WidgetOptions, in context: Context) async -> Timeline<PCEntry> {
        let entry = await makeEntry(configuration, context, preview: false)
        return Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(15 * 60)))
    }

    private func makeEntry(_ options: WidgetOptions, _ context: Context, preview: Bool) async -> PCEntry {
        let state = preview ? nil : WidgetStore.loadState()
        let frame = preview ? nil : WidgetStore.loadFrame().flatMap(UIImage.init(data:))
        let status = preview ? .on : await PCProbe.status(state, hasFrame: frame != nil)
        let picture = status == .session ? frame : WidgetArt.desk(on: status != .off, wide: context.family == .systemMedium)
        let art = WidgetArt.make(picture, size: context.displaySize, design: options.design,
                                 blurred: status == .session && options.blurLastScreen)
        return PCEntry(status: status, leftAt: state?.leftAt, url: state?.connectURL, design: options.design,
                       glassStyle: options.glass, background: art.background, glass: art.glass)
    }
}

// MARK: Views

struct PCWidgetView: View {
    let entry: PCEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var symbol: String { entry.status == .off ? "power" : "play.fill" }

    private var action: String {
        switch entry.status {
        case .off: "깨우고 연결"
        case .session: "이어하기"
        case .on, .unknown: "연결"
        }
    }

    private var detail: String {
        switch entry.status {
        case .off: "꺼짐"
        case .on: "켜짐"
        case .unknown: "연결하기"
        case .session: entry.leftAt.map(Self.shortTime) ?? "이어하기"
        }
    }

    private static func shortTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        if calendar.isDateInYesterday(date) { return "어제" }
        return "\(calendar.component(.month, from: date))월 \(calendar.component(.day, from: date))일"
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if entry.design == .band {
                    Label(action, systemImage: symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 17)
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("내 PC").font(.system(size: 16, weight: .semibold))
                        Text(detail).font(.system(size: 13)).opacity(0.84)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding([.leading, .bottom], 16)
                    if let frame = WidgetArt.buttonFrame(entry.design, in: proxy.size) {
                        button(frame.width).position(x: frame.midX, y: frame.midY)
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .containerBackground(for: .widget) {
            if let background = entry.background {
                Image(uiImage: background).resizable().scaledToFill()
            } else {
                Color(red: 0.08, green: 0.1, blue: 0.2)
            }
        }
        .widgetURL(entry.url)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("내 PC, \(detail)")
        .accessibilityHint(action)
    }

    @ViewBuilder
    private func button(_ diameter: CGFloat) -> some View {
        let icon = Image(systemName: symbol)
            .font(.system(size: diameter * 0.39, weight: .semibold))
            .offset(x: symbol == "power" ? 0 : diameter * 0.025)
            .frame(width: diameter, height: diameter)
        if renderingMode != .fullColor {
            // Clear and tinted Home Screens supply their own glass and drop our colors.
            icon.overlay(Circle().strokeBorder(.white.opacity(0.5), lineWidth: 1))
        } else if entry.glassStyle == .system {
            icon.glassEffect(.clear, in: Circle())
        } else {
            icon.background(drawnGlass)
        }
    }

    private var drawnGlass: some View {
        ZStack {
            if let glass = entry.glass { Image(uiImage: glass).resizable() }
            LinearGradient(stops: [.init(color: .white.opacity(0.24), location: 0),
                                   .init(color: .white.opacity(0.05), location: 0.55),
                                   .init(color: .white.opacity(0.14), location: 1)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .clipShape(Circle())
        // Light catches the rim at the top left and, weaker, at the bottom right.
        .overlay(Circle().strokeBorder(
            LinearGradient(stops: [.init(color: .white.opacity(0.85), location: 0),
                                   .init(color: .white.opacity(0.12), location: 0.42),
                                   .init(color: .white.opacity(0.1), location: 0.62),
                                   .init(color: .white.opacity(0.55), location: 1)],
                           startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 6, y: 4)
    }
}

// MARK: Widgets

struct PCWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "VoidLinkPC", intent: WidgetOptions.self, provider: PCProvider()) { entry in
            PCWidgetView(entry: entry)
        }
        .configurationDisplayName("내 PC")
        .description("눌러서 PC에 바로 연결합니다. 길게 눌러 디자인을 바꿀 수 있습니다.")
        .supportedFamilies([.systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

struct LockEntry: TimelineEntry {
    let date: Date
    let url: URL?
}

struct LockProvider: TimelineProvider {
    private var current: LockEntry { LockEntry(date: Date(), url: WidgetStore.loadState()?.connectURL) }

    func placeholder(in context: Context) -> LockEntry { LockEntry(date: Date(), url: nil) }
    func getSnapshot(in context: Context, completion: @escaping (LockEntry) -> Void) { completion(current) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<LockEntry>) -> Void) {
        completion(Timeline(entries: [current], policy: .never))
    }
}

struct PCLockWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "VoidLinkPCLock", provider: LockProvider()) { entry in
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "play.desktopcomputer").font(.system(size: 24, weight: .medium))
            }
            .containerBackground(for: .widget) { Color.clear }
            .widgetURL(entry.url)
            .accessibilityLabel("PC 연결")
        }
        .configurationDisplayName("PC 연결")
        .description("잠금 화면에서 PC에 바로 연결합니다.")
        .supportedFamilies([.accessoryCircular])
    }
}

struct PCControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "VoidLinkPCControl") {
            ControlWidgetButton(action: ConnectPCIntent()) {
                Label("PC 연결", systemImage: "play.desktopcomputer")
            }
        }
        .displayName("PC 연결")
        .description("PC에 바로 연결합니다.")
    }
}

@main
struct VoidLinkWidgets: WidgetBundle {
    var body: some Widget {
        PCWidget()
        PCLockWidget()
        PCControl()
    }
}
