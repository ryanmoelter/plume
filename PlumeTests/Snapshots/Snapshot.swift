import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Plume

/// The appearances a snapshot is recorded in. Each one is its own reference.
enum SnapshotAppearance: String, CaseIterable, Sendable {
    case light, dark

    var colorScheme: ColorScheme { self == .light ? .light : .dark }

    var nsAppearance: NSAppearance {
        NSAppearance(named: self == .light ? .aqua : .darkAqua)!
    }

    /// Opaque, and independent of the system's window color, so a
    /// transparent view still compares against the same pixels everywhere.
    var background: Color {
        self == .light ? Color(red: 1, green: 1, blue: 1) : Color(red: 0.12, green: 0.12, blue: 0.12)
    }
}

/// How far an image may stray from its reference. A pixel counts as
/// different when any channel moves by more than `perChannel` (out of 255),
/// and the snapshot fails when more than `fraction` of its pixels do.
struct SnapshotTolerance: Sendable {
    var perChannel: Int
    var fraction: Double

    static let exact = SnapshotTolerance(perChannel: 0, fraction: 0)
    /// Absorbs antialiasing noise between GPUs. A one-point shift of a small
    /// glyph still moves well over this many pixels.
    static let `default` = SnapshotTolerance(perChannel: 6, fraction: 0.0005)
}

/// Renders a view to an image the same way on every machine, and compares it
/// to a reference PNG checked in under `Snapshots/References`.
///
/// Everything that would otherwise come from the developer's machine is
/// pinned: appearance, scale, accent, theme, locale, time zone, dynamic type
/// and background. `docs/testing.md` covers recording and the limits.
@MainActor
enum Snapshot {
    static let scale: CGFloat = 2

    /// Set through xcodebuild as `TEST_RUNNER_PLUME_RECORD_SNAPSHOTS=1`.
    static var isRecording: Bool {
        ProcessInfo.processInfo.environment["PLUME_RECORD_SNAPSHOTS"] == "1"
    }

    /// Plume's bundled Lum theme, the default a user without a ghostty
    /// theme sees. Without definitions the accent falls back to the system's.
    static let themeDefinitions = GhosttyRuntime.bundledLumDefinitions

    static func fixedTheme(_ scheme: ColorScheme) -> Theme {
        Theme(
            colors: Palette(colorScheme: scheme, definitions: themeDefinitions, accent: .extended(.blueberry, bright: false)),
            dimensions: Dimensions(bodySize: CGFloat(AppSettings.defaultChatFontSize)),
            typography: Typography(bodySize: CGFloat(AppSettings.defaultChatFontSize))
        )
    }

    /// Status and chat colors (`ChatRole`, `ThemeChrome`) read the shared
    /// runtime's theme, which the test host loaded from the developer's
    /// ghostty config. Rendering is synchronous on the main actor, so no
    /// other test sees the swap.
    static func withPinnedRuntimeTheme<T>(_ body: () -> T) -> T {
        let runtime = GhosttyRuntime.shared
        let previous = runtime.resolvedThemeDefinitions
        guard previous != themeDefinitions else { return body() }
        runtime.adopt(themeDefinitions)
        defer { runtime.adopt(previous) }
        return body()
    }

    /// `width` pins the view to that width; nil lets it take its ideal size.
    static func render(_ view: some View, width: CGFloat?, appearance: SnapshotAppearance) -> CGImage? {
        let root = SnapshotRoot(appearance: appearance, width: width, content: view)
        let renderer = ImageRenderer(content: root)
        renderer.scale = scale
        renderer.isOpaque = true
        var image: CGImage?
        withPinnedRuntimeTheme {
            appearance.nsAppearance.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        }
        return image
    }

    /// For content `ImageRenderer` can't draw: AppKit views, and SwiftUI
    /// controls backed by them. The view is laid out at `size` with no
    /// window, and drawn into a bitmap at `scale` whatever the screen's.
    static func render(_ view: NSView, size: CGSize, appearance: SnapshotAppearance) -> CGImage? {
        view.appearance = appearance.nsAppearance
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let bitmap = bitmap.retagging(with: .sRGB) else { return nil }
        bitmap.size = size
        withPinnedRuntimeTheme {
            appearance.nsAppearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                NSColor(appearance.background).setFill()
                CGRect(origin: .zero, size: size).fill()
                NSGraphicsContext.restoreGraphicsState()
                view.cacheDisplay(in: view.bounds, to: bitmap)
            }
        }
        return bitmap.cgImage
    }

    /// A hosting view sized the way the app would size it: measured with
    /// `NSHostingController.sizeThatFits`, since `NSHostingView.fittingSize`
    /// collapses under a pinned frame.
    static func hostingView(_ view: some View, width: CGFloat, appearance: SnapshotAppearance) -> (NSView, CGSize) {
        let root = SnapshotRoot(appearance: appearance, width: width, content: view)
        let size = NSHostingController(rootView: root).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        return (host, CGSize(width: width, height: size.height.rounded(.up)))
    }
}

/// Everything a snapshot pins, wrapped around the view under test. A fresh
/// root inherits nothing from a window, so the theme is installed here — a
/// fixed one, never `plumeTheme`, which reads the developer's ghostty theme
/// and settings.
struct SnapshotRoot<Content: View>: View {
    let appearance: SnapshotAppearance
    let width: CGFloat?
    let content: Content

    var body: some View {
        let theme = Snapshot.fixedTheme(appearance.colorScheme)
        sized
            .background(appearance.background)
            .environment(\.theme, theme)
            .tint(theme.colors.selection)
            .environment(\.colorScheme, appearance.colorScheme)
            .environment(\.appearsActive, true)
            .environment(\.locale, Locale(identifier: "en_US_POSIX"))
            .environment(\.timeZone, TimeZone(identifier: "UTC")!)
            .environment(\.calendar, Calendar(identifier: .gregorian))
            .environment(\.dynamicTypeSize, .large)
            .environment(\.layoutDirection, .leftToRight)
            .environment(\.displayScale, Snapshot.scale)
            .transaction { $0.disablesAnimations = true }
    }

    @ViewBuilder
    private var sized: some View {
        if let width {
            content.frame(width: width)
        } else {
            content.fixedSize()
        }
    }
}

/// Renders `view` in each appearance and compares it to its reference.
@MainActor
func expectSnapshot(
    of view: some View,
    named name: String,
    width: CGFloat? = nil,
    appearances: [SnapshotAppearance] = SnapshotAppearance.allCases,
    tolerance: SnapshotTolerance = .default,
    filePath: String = #filePath,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    for appearance in appearances {
        let image = Snapshot.render(view, width: width, appearance: appearance)
        SnapshotComparison.check(image, name: name, appearance: appearance, tolerance: tolerance, filePath: filePath, sourceLocation: sourceLocation)
    }
}

/// The AppKit path: hosts `view` in an `NSHostingView` at `width`, for a
/// view with controls `ImageRenderer` leaves out.
@MainActor
func expectHostedSnapshot(
    of view: some View,
    named name: String,
    width: CGFloat,
    appearances: [SnapshotAppearance] = SnapshotAppearance.allCases,
    tolerance: SnapshotTolerance = .default,
    filePath: String = #filePath,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    for appearance in appearances {
        let (host, size) = Snapshot.hostingView(view, width: width, appearance: appearance)
        guard size.height < 4_000 else {
            Issue.record("\(name) measures \(size.height) pt tall; give it a fixed or ideal height.", sourceLocation: sourceLocation)
            continue
        }
        let image = Snapshot.render(host, size: size, appearance: appearance)
        if let image, WindowCapture.isUniform(image) {
            Issue.record("\(name) rendered as one flat color (\(WindowCapture.displayState)). cacheDisplay draws nothing while the session is locked.", sourceLocation: sourceLocation)
            continue
        }
        SnapshotComparison.check(image, name: name, appearance: appearance, tolerance: tolerance, filePath: filePath, sourceLocation: sourceLocation)
    }
}

@MainActor
enum SnapshotComparison {
    static func check(
        _ image: CGImage?,
        name: String,
        appearance: SnapshotAppearance,
        tolerance: SnapshotTolerance,
        filePath: String,
        sourceLocation: SourceLocation
    ) {
        let suite = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        // The synchronized group copies every reference into the test
        // bundle's root, so names must be unique across suites.
        let fileName = "\(suite).\(name).\(appearance.rawValue).png"
        guard let image, let actual = RGBAImage(image) else {
            Issue.record("Could not render snapshot \(fileName)", sourceLocation: sourceLocation)
            return
        }
        let referenceURL = referencesDirectory.appending(path: fileName)

        if Snapshot.isRecording {
            do {
                try FileManager.default.createDirectory(at: referenceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try actual.pngData().write(to: referenceURL)
                try Data((currentSystem + "\n").utf8).write(to: recordedOnURL)
            } catch {
                Issue.record("Could not write \(referenceURL.path): \(error)", sourceLocation: sourceLocation)
                return
            }
            Issue.record("Recorded \(fileName). Run again without PLUME_RECORD_SNAPSHOTS to compare.", sourceLocation: sourceLocation)
            return
        }

        let stale = artifactURLs(suite: suite, fileName: fileName)
        try? FileManager.default.removeItem(at: stale.actual)
        try? FileManager.default.removeItem(at: stale.diff)

        guard let data = try? Data(contentsOf: referenceURL),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let referenceImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let reference = RGBAImage(referenceImage)
        else {
            let artifacts = writeArtifacts(suite: suite, fileName: fileName, actual: actual, diff: nil)
            Issue.record(
                "No reference for \(fileName). Record it with TEST_RUNNER_PLUME_RECORD_SNAPSHOTS=1. The rendered image is at \(artifacts.path).",
                sourceLocation: sourceLocation
            )
            return
        }

        guard let result = reference.compare(to: actual, perChannel: tolerance.perChannel) else {
            let artifacts = writeArtifacts(suite: suite, fileName: fileName, actual: actual, diff: nil)
            Issue.record(
                "\(fileName) is \(actual.width)×\(actual.height) px; its reference is \(reference.width)×\(reference.height). \(systemNote)Images are in \(artifacts.path).",
                sourceLocation: sourceLocation
            )
            return
        }
        let allowed = Int((Double(actual.width * actual.height) * tolerance.fraction).rounded(.down))
        guard result.differing > allowed else { return }
        let artifacts = writeArtifacts(suite: suite, fileName: fileName, actual: actual, diff: result.diff())
        Issue.record(
            "\(fileName) differs from its reference in \(result.differing) px (\(allowed) allowed). \(systemNote)Images are in \(artifacts.path).",
            sourceLocation: sourceLocation
        )
    }

    static var referencesDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "References", directoryHint: .isDirectory)
    }

    static var recordedOnURL: URL { referencesDirectory.appending(path: "SnapshotReferencesRecordedOn.txt") }

    static var failuresDirectory: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "PlumeSnapshotFailures", directoryHint: .isDirectory)
    }

    /// Text rasterization changes between macOS releases, so a mismatch
    /// names both systems when they differ.
    static var currentSystem: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private static var systemNote: String {
        let recorded = (try? String(contentsOf: recordedOnURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let recorded, recorded != currentSystem else { return "" }
        return "References were recorded on \(recorded); this is \(currentSystem). "
    }

    private static func artifactURLs(suite: String, fileName: String) -> (actual: URL, diff: URL) {
        let directory = failuresDirectory.appending(path: suite, directoryHint: .isDirectory)
        let stem = (fileName as NSString).deletingPathExtension
        return (directory.appending(path: "\(stem).actual.png"), directory.appending(path: "\(stem).diff.png"))
    }

    private static func writeArtifacts(suite: String, fileName: String, actual: RGBAImage, diff: RGBAImage?) -> URL {
        let urls = artifactURLs(suite: suite, fileName: fileName)
        let directory = urls.actual.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let actualData = actual.pngData()
        try? actualData.write(to: urls.actual)
        Attachment.record(actualData, named: urls.actual.lastPathComponent)
        if let diff {
            let diffData = diff.pngData()
            try? diffData.write(to: urls.diff)
            Attachment.record(diffData, named: urls.diff.lastPathComponent)
        }
        return directory
    }
}

/// Pixels as 8-bit RGBA in sRGB, so a reference and a render compare
/// byte for byte whatever color space either came in.
struct RGBAImage {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return nil }
    }

    var cgImage: CGImage? {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    func pngData() -> Data {
        guard let cgImage else { return Data() }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) ?? Data()
    }

    /// Nil when the sizes differ. The diff paints differing pixels red over
    /// a faded copy of the reference.
    func compare(to other: RGBAImage, perChannel: Int) -> (differing: Int, diff: () -> RGBAImage)? {
        guard width == other.width, height == other.height else { return nil }
        func differs(_ index: Int) -> Bool {
            (0..<4).contains { abs(Int(pixels[index + $0]) - Int(other.pixels[index + $0])) > perChannel }
        }
        let differing = stride(from: 0, to: pixels.count, by: 4).count(where: differs)
        let diff = {
            var diff = [UInt8](repeating: 255, count: pixels.count)
            for index in stride(from: 0, to: pixels.count, by: 4) {
                if differs(index) {
                    diff[index + 1] = 0
                    diff[index + 2] = 0
                } else {
                    for channel in 0..<3 {
                        diff[index + channel] = UInt8(255 - (255 - Int(pixels[index + channel])) / 4)
                    }
                }
            }
            return RGBAImage(width: width, height: height, pixels: diff)
        }
        return (differing, diff)
    }
}
