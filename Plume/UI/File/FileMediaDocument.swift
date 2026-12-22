import AppKit
import AVFoundation
import Foundation
import ImageIO
import Observation

/// One image or video per tab ID, kept while the tab lives so showing it
/// again draws at once and a video keeps its place. `TaskStore.forgetTab`
/// drops it.
@MainActor
final class FileMediaStore {
    static let shared = FileMediaStore()

    /// How much decoded image hidden tabs may hold: room for one of the
    /// largest images Plume decodes, or dozens of screenshots.
    nonisolated static let hiddenImageBytes = RemoteMediaLimits.maxImagePixels * 4

    private let hiddenLimit: Int
    private var documents: [UUID: FileMediaDocument] = [:]
    /// Hidden tabs' documents, the longest hidden first.
    private var hidden: [UUID] = []

    init(hiddenLimit: Int = hiddenImageBytes) {
        self.hiddenLimit = hiddenLimit
    }

    /// The tab's document, replacing one for another file.
    func document(for tabID: UUID, path: String) -> FileMediaDocument {
        if let existing = documents[tabID], existing.path == path { return existing }
        documents[tabID]?.close()
        let document = FileMediaDocument(path: path)
        document.didLoadHidden = { [weak self] in self?.trimHidden() }
        documents[tabID] = document
        return document
    }

    func existingDocument(for tabID: UUID) -> FileMediaDocument? {
        documents[tabID]
    }

    func show(tabID: UUID, path: String) -> FileMediaDocument {
        let document = document(for: tabID, path: path)
        hidden.removeAll { $0 == tabID }
        document.didAppear()
        return document
    }

    func hide(tabID: UUID, _ document: FileMediaDocument) {
        document.didDisappear()
        guard documents[tabID] === document, !document.isShown else { return }
        hidden.removeAll { $0 == tabID }
        hidden.append(tabID)
        trimHidden()
    }

    func forget(tabID: UUID) {
        hidden.removeAll { $0 == tabID }
        documents.removeValue(forKey: tabID)?.close()
    }

    private func trimHidden() {
        var total = 0
        for tabID in hidden.reversed() {
            guard let document = documents[tabID], document.imageBytes > 0 else { continue }
            total += document.imageBytes
            if total > hiddenLimit { document.releaseImage() }
        }
    }
}

/// Why a file that is there can't be shown.
nonisolated enum FileMediaFailure: String, Sendable {
    /// Past `RemoteMediaLimits`.
    case tooLarge = "too-large"
    case unreadable
}

/// The image or video a file tab shows. It watches its file only while some
/// view shows it, and checks the file again each time one appears. What is
/// on screen stays there until a newer version has loaded.
@MainActor
@Observable
final class FileMediaDocument {
    enum Phase {
        case loading
        case image(NSImage, isAnimated: Bool)
        case video(AVPlayer, naturalSize: CGSize)
        case failed(FileMediaFailure)
        case missing

        var word: String {
            switch self {
            case .loading: "loading"
            case .image(_, isAnimated: false): "image"
            case .image(_, isAnimated: true): "animated"
            case .video: "video"
            case .failed: "failed"
            case .missing: "missing"
            }
        }

        var hasMedia: Bool {
            switch self {
            case .image, .video: true
            case .loading, .failed, .missing: false
            }
        }

        /// In points.
        var naturalSize: CGSize? {
            switch self {
            case .image(let image, _): image.size
            case .video(_, let size): size
            case .loading, .failed, .missing: nil
            }
        }
    }

    let path: String
    let content: FileTabContent
    private(set) var phase: Phase = .loading
    /// How many versions of the file have been shown, so a driver can tell a
    /// reload from the version before it.
    private(set) var loadCount = 0

    /// Decoded bytes held by an image.
    @ObservationIgnored private(set) var imageBytes = 0
    @ObservationIgnored private var stamp: LocalFileStamp?
    /// Runs when a load finishes after the last view went.
    @ObservationIgnored var didLoadHidden: (() -> Void)?
    @ObservationIgnored let savedZoom = FileImageSavedZoom()
    /// Views showing it: a tab can be on screen in two windows.
    @ObservationIgnored private var viewCount = 0
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var pendingCheck: Task<Void, Never>?
    @ObservationIgnored private var startedChecks = 0
    @ObservationIgnored private var appliedCheck = 0
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let retryDelay: Duration

    init(path: String, debounce: Duration = .milliseconds(250), retryDelay: Duration = .seconds(1)) {
        self.path = path
        content = FileTabContent.shown(for: path)
        self.debounce = debounce
        self.retryDelay = retryDelay
    }

    var url: URL { URL(fileURLWithPath: path) }
    var fileName: String { (path as NSString).lastPathComponent }
    var isShown: Bool { viewCount > 0 }

    func didAppear() {
        viewCount += 1
        guard viewCount == 1 else { return }
        // Before the first read, so a write during it is noticed.
        let watcher = FileWatcher(url: url, createsFile: false) { [weak self] in
            self?.scheduleCheck()
        }
        watcher.start()
        self.watcher = watcher
        Task { await checkDisk() }
    }

    func didDisappear() {
        viewCount = max(viewCount - 1, 0)
        guard viewCount == 0 else { return }
        stopWatching()
        if case .video(let player, _) = phase { player.pause() }
    }

    func close() {
        isClosed = true
        stopWatching()
        if case .video(let player, _) = phase { player.pause() }
    }

    /// Frees a hidden tab's decoded image. The next view loads it again.
    func releaseImage() {
        guard case .image = phase else { return }
        phase = .loading
        stamp = nil
        imageBytes = 0
    }

    /// Loads the file unless it already has.
    func loaded() async {
        if case .loading = phase { await checkDisk() }
    }

    /// Shows what the file holds now, if that differs from what is shown.
    func checkDisk() async {
        startedChecks += 1
        let check = startedChecks
        let known = phase.hasMedia ? stamp : nil
        var read = await Self.read(url, content: content, known: known)
        if !read.keepsMedia, phase.hasMedia {
            // Often a writer halfway through replacing the file.
            try? await Task.sleep(for: retryDelay)
            guard !Task.isCancelled else { return }
            read = await Self.read(url, content: content, known: known)
        }
        guard !isClosed, check > appliedCheck else { return }
        appliedCheck = check
        apply(read)
        if !isShown { didLoadHidden?() }
    }

    private func scheduleCheck() {
        pendingCheck?.cancel()
        pendingCheck = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await checkDisk()
        }
    }

    private func stopWatching() {
        pendingCheck?.cancel()
        pendingCheck = nil
        watcher?.stop()
        watcher = nil
    }

    private func apply(_ read: Read) {
        switch read {
        case .unchanged:
            return
        case .image(let image, let isAnimated, let bytes, let stamp):
            // Two overlapping first loads read the same version.
            guard !phase.hasMedia || stamp != self.stamp else { return }
            phase = .image(image, isAnimated: isAnimated)
            imageBytes = bytes
            self.stamp = stamp
            loadCount += 1
        case .video(let size, let stamp):
            guard !phase.hasMedia || stamp != self.stamp else { return }
            if case .video(let player, _) = phase { player.pause() }
            phase = .video(AVPlayer(url: url), naturalSize: size)
            self.stamp = stamp
            loadCount += 1
        case .failed, .missing:
            if case .video(let player, _) = phase { player.pause() }
            if case .failed(let failure) = read { phase = .failed(failure) } else { phase = .missing }
            imageBytes = 0
            stamp = nil
        }
    }

    // MARK: Off the main thread

    nonisolated enum Read: Sendable {
        case unchanged
        case image(NSImage, isAnimated: Bool, bytes: Int, stamp: LocalFileStamp)
        case video(CGSize, stamp: LocalFileStamp)
        case failed(FileMediaFailure)
        case missing

        var keepsMedia: Bool {
            switch self {
            case .unchanged, .image, .video: true
            case .failed, .missing: false
            }
        }
    }

    /// Pixels to the point an SVG is rasterized at: enough to stay sharp at
    /// the largest zoom on a 2x display, until `maxSVGPixels` caps it.
    nonisolated static let svgScale = FileImageZoomMath.maximum * 2

    /// The stamp is read before decoding, so a write during the decode leaves
    /// it stale and the next check reads the file again. It is the target's
    /// when `url` is a symlink.
    @concurrent
    nonisolated static func read(_ url: URL, content: FileTabContent, known: LocalFileStamp?) async -> Read {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return .missing }
        let target = url.resolvingSymlinksInPath()
        guard let stamp = LocalFileStamp(target) else { return .missing }
        if stamp == known { return .unchanged }
        guard let type = try? manager.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType,
              type == .typeRegular
        else { return .failed(.unreadable) }
        switch content {
        case .image:
            guard let resolved = RemoteMediaStore.decodedImage(url, maxPixelSize: nil, svgScale: svgScale),
                  case .image(let image, _, let isAnimated) = resolved.entry
            else { return .failed(isTooLarge(imageAt: url) ? .tooLarge : .unreadable) }
            if let size = naturalSize(ofImageAt: url, decoded: image.size) { image.size = size }
            return .image(image, isAnimated: isAnimated, bytes: resolved.cost, stamp: stamp)
        case .video:
            guard let size = await RemoteMediaStore.videoSize(url) else { return .failed(.unreadable) }
            return .video(size, stamp: stamp)
        case .markdown:
            return .failed(.unreadable)
        }
    }

    /// Whether an image that didn't decode was refused for its size.
    private nonisolated static func isTooLarge(imageAt url: URL) -> Bool {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetType(source) != nil {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int
            else { return false }
            return RemoteMediaLimits.budget(frames: CGImageSourceGetCount(source), width: width, height: height) == .refuse
        }
        guard url.pathExtension.lowercased() == "svg", let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        if data.count > Int(RemoteMediaLimits.imageBytes) { return true }
        guard let size = NSImage(data: data)?.size else { return false }
        return size.width * size.height > CGFloat(RemoteMediaLimits.maxImagePixels)
    }

    /// Nil for an SVG, which has a size in points already. `decoded` counts
    /// two pixels to the point, the size the chat draws at.
    private nonisolated static func naturalSize(ofImageAt url: URL, decoded: CGSize) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetType(source) != nil,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        return ImageNaturalSize.size(
            pixels: CGSize(width: decoded.width * 2, height: decoded.height * 2),
            pointsPerPixel: ImageNaturalSize.pointsPerPixel(properties)
        )
    }
}
