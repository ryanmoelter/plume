import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import os
import SwiftUI
import UniformTypeIdentifiers

/// Downloads remote media into the disk cache and returns the cached file.
nonisolated protocol RemoteMediaFetching: Sendable {
    func fetch(_ url: URL) async throws -> RemoteMediaFile
}

nonisolated struct RemoteMediaFile: Sendable {
    let file: URL
    /// The response's content type, or nil for a cached file, whose extension
    /// says the same thing.
    var mimeType: String?
}

nonisolated struct RemoteMediaError: Error {
    let message: String
}

/// Where markdown came from, which decides what its media may load.
nonisolated enum MarkdownSourceTrust: Sendable {
    /// The user's own conversation: a local path is the agent's screenshot.
    case local
    /// A forge's pull request or comment, written by anyone: a local path
    /// is never read.
    case forge
}

extension EnvironmentValues {
    @Entry var markdownSourceTrust: MarkdownSourceTrust = .local
}

/// Where a media reference points, or nil for one Plume won't load.
nonisolated enum RemoteMediaLocation: Equatable {
    case remote(URL)
    case file(URL)

    /// `http(s)` loads over the network, `file://`, an absolute path and
    /// `~/` load from disk. Any other scheme, and a relative path, which has
    /// nothing to be relative to, are refused.
    init?(_ source: String) {
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("/") {
            self = .file(URL(fileURLWithPath: trimmed))
            return
        }
        if trimmed.hasPrefix("~/") {
            self = .file(URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath))
            return
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            guard url.host?.isEmpty == false else { return nil }
            self = .remote(url)
        case "file": self = .file(url)
        default: return nil
        }
    }

    /// The page to send someone to when Plume can't show the media itself.
    /// The browser has the user's GitHub session, so a private attachment
    /// opens there.
    var browserURL: URL? {
        if case let .remote(url) = self { return url }
        return nil
    }
}

/// What media loads on its own, what waits for a click, and which requests
/// carry the user's GitHub token.
nonisolated enum RemoteMediaPolicy {
    enum Decision: Equatable {
        case load
        /// Loads only once the user asks, since fetching it tells `host` the
        /// user read the page.
        case askFirst(host: String)
        /// Never loads: shown as a card that links out where it can.
        case refuse
    }

    static func decision(for media: MarkdownMedia, trust: MarkdownSourceTrust) -> Decision {
        if MarkdownMedia.unplayableVideoExtensions.contains(MarkdownMedia.fileExtension(of: media.source)) {
            return .refuse
        }
        switch RemoteMediaLocation(media.source) {
        case nil: return .refuse
        case .file: return trust == .local ? .load : .refuse
        case let .remote(url): return autoLoads(url) ? .load : .askFirst(host: url.host ?? url.absoluteString)
        }
    }

    /// GitHub's attachments and anything on `githubusercontent.com`: avatars,
    /// private user images and camo's proxied images.
    static func autoLoads(_ url: URL) -> Bool {
        if MarkdownMedia.isGitHubAttachment(url) { return true }
        guard isPlainHTTPS(url), let host = url.host?.lowercased() else { return false }
        return host == "githubusercontent.com" || host.hasSuffix(".githubusercontent.com")
    }

    /// Where an automatic load may be redirected: anywhere it could have
    /// started, or the storage GitHub signs attachment URLs over to.
    static func isAllowedRedirect(_ url: URL) -> Bool {
        if autoLoads(url) { return true }
        guard isPlainHTTPS(url), let host = url.host?.lowercased() else { return false }
        return host.range(of: #"^github-production-user-asset-[a-z0-9]+\.s3\.amazonaws\.com$"#, options: .regularExpression) != nil
    }

    /// Only GitHub's own attachment URLs, which 404 without the token for a
    /// private repository. Never another host, `api.github.com` included,
    /// and never plain `http`.
    static func authorizes(_ url: URL?) -> Bool {
        guard let url else { return false }
        return MarkdownMedia.isGitHubAttachment(url)
    }

    /// The request a redirect leads to, or nil to refuse it.
    ///
    /// The token is dropped unless the new URL qualifies on its own: GitHub
    /// redirects an attachment to signed storage, which must never see it. A
    /// load that started on its own may only go where `isAllowedRedirect`
    /// says; one the user asked for may go to any `http(s)` URL.
    static func redirected(_ request: URLRequest, from original: URL?) -> URLRequest? {
        guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return nil
        }
        if let original, autoLoads(original), !isAllowedRedirect(url) { return nil }
        var request = request
        if !authorizes(url) {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func isPlainHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
    }
}

/// The largest download Plume keeps, by what the response says it is.
nonisolated enum RemoteMediaLimits {
    static let imageBytes: Int64 = 50 << 20
    static let videoBytes: Int64 = 500 << 20

    static func cap(mimeType: String?) -> Int64 {
        mimeType?.lowercased().hasPrefix("video/") == true ? videoBytes : imageBytes
    }

    /// `expected` is the response's `Content-Length`, or -1 when it sent none.
    static func exceeds(mimeType: String?, expected: Int64, received: Int64) -> Bool {
        let cap = cap(mimeType: mimeType)
        return expected > cap || received > cap
    }
}

/// The user's `gh` token for github.com, kept only in memory. A failed
/// lookup is asked again next time, so signing in to `gh` mid-session works.
actor GitHubAuthToken {
    static let shared = GitHubAuthToken()

    private var token: String?
    private var lookup: Task<String?, Never>?

    func value() async -> String? {
        if let token { return token }
        if let lookup { return await lookup.value }
        let task = Task<String?, Never> {
            guard let data = try? await GHCommand.run(
                arguments: ["auth", "token", "--hostname", "github.com"],
                in: NSHomeDirectory(),
                timeout: .seconds(10)
            ) else { return nil }
            let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return token.isEmpty ? nil : token
        }
        lookup = task
        let found = await task.value
        lookup = nil
        token = found
        return found
    }
}

/// Remote media on disk, under the user's caches folder and keyed by a hash
/// of the URL, so a relaunch doesn't download it again and a full-size image
/// has a file to open.
///
/// A file's extension comes from what its bytes are, never from the URL, and
/// only from `allowedExtensions`, because opening it hands it to whichever
/// app claims that extension.
nonisolated enum RemoteMediaDiskCache {
    static let allowedExtensions: Set<String> = ["png", "jpg", "gif", "heic", "webp", "tiff", "bmp", "mp4", "mov", "m4v"]
    static let sizeLimit: Int64 = 1 << 30

    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches
            .appending(path: Bundle.main.bundleIdentifier ?? "com.ryanmoelter.Plume", directoryHint: .isDirectory)
            .appending(path: "remote-media", directoryHint: .isDirectory)
    }

    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// One folder per URL holding one `media.<ext>`. A hit counts as a use
    /// for eviction.
    static func cachedFile(for url: URL, in directory: URL = directory) -> URL? {
        let folder = directory.appending(path: key(for: url), directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard let file = files.first(where: {
            $0.lastPathComponent.hasPrefix("media.") && allowedExtensions.contains($0.pathExtension)
        }) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return file
    }

    /// Moves `temporary` into the cache. It lands under a unique name first
    /// and is renamed over the old file, so a reader never sees half of one.
    static func store(_ temporary: URL, for url: URL, fileExtension: String, in directory: URL = directory) throws -> URL {
        guard allowedExtensions.contains(fileExtension) else {
            throw RemoteMediaError(message: "unsupported media type \(fileExtension)")
        }
        let folder = directory.appending(path: key(for: url), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appending(path: ".staging-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: temporary, to: staging)
        let destination = folder.appending(path: "media.\(fileExtension)")
        guard rename(staging.path, destination.path) == 0 else {
            try? FileManager.default.removeItem(at: staging)
            throw RemoteMediaError(message: "could not store media: errno \(errno)")
        }
        let others = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for other in others where other.lastPathComponent != destination.lastPathComponent && !other.lastPathComponent.hasPrefix(".") {
            try? FileManager.default.removeItem(at: other)
        }
        return destination
    }

    /// The extension for bytes the response called `mimeType`, or nil for
    /// anything outside `allowedExtensions`. A video is taken at the
    /// server's word, since AVFoundation reads its own container; an image
    /// is sniffed.
    static func fileExtension(mimeType: String?, sniffing file: URL) -> String? {
        switch mimeType?.lowercased() {
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        default: break
        }
        if mimeType?.lowercased().hasPrefix("video/") == true { return nil }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier)
        else { return nil }
        let known: [(UTType, String)] = [
            (.png, "png"), (.jpeg, "jpg"), (.gif, "gif"), (.heic, "heic"), (.webP, "webp"), (.tiff, "tiff"), (.bmp, "bmp"),
        ]
        return known.first { type.conforms(to: $0.0) }?.1
    }

    /// Removes the least recently used entries until the cache fits `limit`.
    static func evict(in directory: URL = directory, limit: Int64 = sizeLimit) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var entries: [(folder: URL, size: Int64, used: Date)] = folders.map { folder in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
            var size: Int64 = 0
            var used = Date.distantPast
            for file in files {
                let values = try? file.resourceValues(forKeys: Set(keys))
                size += Int64(values?.fileSize ?? 0)
                used = max(used, values?.contentModificationDate ?? .distantPast)
            }
            return (folder, size, used)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        entries.sort { $0.used < $1.used }
        for entry in entries where total > limit {
            try? FileManager.default.removeItem(at: entry.folder)
            total -= entry.size
        }
    }
}

/// Fetches over `URLSession`, sending the GitHub token only where
/// `RemoteMediaPolicy` allows, checking every redirect, and aborting a
/// download past `RemoteMediaLimits`.
nonisolated final class URLSessionMediaFetcher: RemoteMediaFetching {
    private let downloader = MediaDownloader()

    func fetch(_ url: URL) async throws -> RemoteMediaFile {
        if let cached = RemoteMediaDiskCache.cachedFile(for: url) { return RemoteMediaFile(file: cached) }
        var request = URLRequest(url: url)
        if RemoteMediaPolicy.authorizes(url), let token = await GitHubAuthToken.shared.value() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (temporary, response) = try await downloader.download(request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let fileExtension = RemoteMediaDiskCache.fileExtension(mimeType: response.mimeType, sniffing: temporary) else {
            throw RemoteMediaError(message: "unsupported media type \(response.mimeType ?? "unknown")")
        }
        let file = try RemoteMediaDiskCache.store(temporary, for: url, fileExtension: fileExtension)
        Task.detached(priority: .background) { RemoteMediaDiskCache.evict() }
        return RemoteMediaFile(file: file, mimeType: response.mimeType)
    }
}

/// Streams a response to a temporary file, so the size cap applies to bytes
/// as they arrive rather than to a finished download.
nonisolated private final class MediaDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Transfer {
        let file: URL
        let handle: FileHandle
        let continuation: CheckedContinuation<(URL, URLResponse), Error>
        var received: Int64 = 0
        var response: URLResponse?
        var failure: Error?

        init(file: URL, handle: FileHandle, continuation: CheckedContinuation<(URL, URLResponse), Error>) {
            self.file = file
            self.handle = handle
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private var session: URLSession!

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func download(_ request: URLRequest) async throws -> (URL, URLResponse) {
        let file = FileManager.default.temporaryDirectory.appending(path: "plume-media-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: file)
        else { throw RemoteMediaError(message: "could not create a download file") }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    transfers[task.taskIdentifier] = Transfer(file: file, handle: handle, continuation: continuation)
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func transfer(for task: URLSessionTask) -> Transfer? {
        lock.withLock { transfers[task.taskIdentifier] }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(RemoteMediaPolicy.redirected(request, from: task.originalRequest?.url))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let transfer = transfer(for: dataTask) else { return completionHandler(.cancel) }
        transfer.response = response
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if !(200..<300).contains(status) {
            transfer.failure = RemoteMediaError(message: "HTTP \(status)")
        } else if RemoteMediaLimits.exceeds(mimeType: response.mimeType, expected: response.expectedContentLength, received: 0) {
            transfer.failure = RemoteMediaError(message: "media is larger than the cap")
        }
        completionHandler(transfer.failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask), transfer.failure == nil else { return }
        transfer.received += Int64(data.count)
        if RemoteMediaLimits.exceeds(mimeType: transfer.response?.mimeType, expected: -1, received: transfer.received) {
            transfer.failure = RemoteMediaError(message: "media is larger than the cap")
            dataTask.cancel()
            return
        }
        do {
            try transfer.handle.write(contentsOf: data)
        } catch {
            transfer.failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        try? transfer.handle.close()
        if let failure = transfer.failure ?? error {
            try? FileManager.default.removeItem(at: transfer.file)
            transfer.continuation.resume(throwing: failure)
        } else if let response = transfer.response {
            transfer.continuation.resume(returning: (transfer.file, response))
        } else {
            try? FileManager.default.removeItem(at: transfer.file)
            transfer.continuation.resume(throwing: RemoteMediaError(message: "no response"))
        }
    }
}

/// Loaded media, kept in memory across remounts so a row scrolled back into
/// view draws at once rather than growing from its placeholder again.
@MainActor
enum RemoteMediaStore {
    enum Entry {
        /// `file` holds the full-size original, for opening in a viewer.
        /// `image` is downsampled, or for an animation the whole image.
        case image(NSImage, file: URL, isAnimated: Bool)
        case video(URL, naturalSize: CGSize?)
        case failed
    }

    struct Resolved {
        let entry: Entry
        /// Decoded bytes, for the memory cache's cost.
        let cost: Int
    }

    /// A failure is retried once it is this old, so a remount after a
    /// network blip or a `gh auth login` loads.
    static let failureLifetime: TimeInterval = 30
    static let memoryCostLimit = 150 << 20
    /// Twice the widest the column draws an image, for a Retina screen.
    private nonisolated static let maxPixelSize = 1600
    /// Beyond this an animation draws its first frame only.
    private nonisolated static let maxAnimationBytes = 100 << 20

    private final class Box {
        let entry: Entry
        let stored: Date

        init(entry: Entry, stored: Date) {
            self.entry = entry
            self.stored = stored
        }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = memoryCostLimit
        return cache
    }()
    private static var inFlight: [String: Task<Resolved, Never>] = [:]
    static var fetcher: any RemoteMediaFetching = defaultFetcher()

    static func cached(_ media: MarkdownMedia, now: Date = Date()) -> Entry? {
        guard let box = cache.object(forKey: media.source as NSString) else { return nil }
        if case .failed = box.entry, now.timeIntervalSince(box.stored) > failureLifetime {
            cache.removeObject(forKey: media.source as NSString)
            return nil
        }
        return box.entry
    }

    /// Loads `media` regardless of `RemoteMediaPolicy`; the caller has
    /// already decided it may.
    static func load(_ media: MarkdownMedia, trust: MarkdownSourceTrust) async -> Entry {
        if let cached = cached(media) { return cached }
        if let running = inFlight[media.source] { return await running.value.entry }
        let fetcher = fetcher
        let task = Task.detached(priority: .userInitiated) {
            await resolve(media, fetcher: fetcher, allowsLocalFiles: trust == .local)
        }
        inFlight[media.source] = task
        let resolved = await task.value
        inFlight[media.source] = nil
        cache.setObject(Box(entry: resolved.entry, stored: Date()), forKey: media.source as NSString, cost: resolved.cost)
        return resolved.entry
    }

    static func reset() {
        cache.removeAllObjects()
    }

    private static func defaultFetcher() -> any RemoteMediaFetching {
        #if DEBUG
        if let fake = FakeRemoteMediaFetcher.fromEnvironment(ProcessInfo.processInfo.environment) { return fake }
        #endif
        return URLSessionMediaFetcher()
    }

    nonisolated static func resolve(_ media: MarkdownMedia, fetcher: any RemoteMediaFetching, allowsLocalFiles: Bool) async -> Resolved {
        let failed = Resolved(entry: .failed, cost: 1)
        let file: URL
        var mimeType: String?
        switch RemoteMediaLocation(media.source) {
        case nil:
            return failed
        case let .file(url):
            guard allowsLocalFiles, FileManager.default.fileExists(atPath: url.path) else { return failed }
            file = url
        case let .remote(url):
            do {
                let fetched = try await fetcher.fetch(url)
                file = fetched.file
                mimeType = fetched.mimeType
            } catch {
                Log.app.info("Remote media failed to load: \(error.localizedDescription, privacy: .public)")
                return failed
            }
        }
        let fileExtension = file.pathExtension.lowercased()
        if MarkdownMedia.unplayableVideoExtensions.contains(fileExtension) { return failed }
        let isVideo = mimeType?.lowercased().hasPrefix("video/") == true
            || MarkdownMedia.videoExtensions.contains(fileExtension)
        if isVideo {
            return Resolved(entry: .video(file, naturalSize: await videoSize(file)), cost: 1)
        }
        return decodedImage(file) ?? failed
    }

    /// Points at 2x, so a Retina capture draws at the size it was taken.
    ///
    /// A GIF or PNG with several frames loads whole so it can animate, unless
    /// its frames would outweigh `maxAnimationBytes`; anything else is
    /// downsampled.
    private nonisolated static func decodedImage(_ file: URL) -> Resolved? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)
        else { return nil }
        let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let frames = CGImageSourceGetCount(source)
        let animationBytes = frames * pixelWidth * pixelHeight * 4
        if frames > 1, type.conforms(to: .gif) || type.conforms(to: .png), animationBytes <= maxAnimationBytes,
           let image = NSImage(contentsOf: file) {
            image.size = NSSize(width: CGFloat(pixelWidth) / 2, height: CGFloat(pixelHeight) / 2)
            return Resolved(entry: .image(image, file: file, isAnimated: true), cost: animationBytes)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // The original's size, not the thumbnail's, so a large image keeps
        // its natural size and only its pixels are reduced.
        let width = CGFloat(pixelWidth > 0 ? pixelWidth : image.width)
        let height = CGFloat(pixelHeight > 0 ? pixelHeight : image.height)
        let rotated = image.width > image.height && height > width || image.width < image.height && width > height
        let size = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        return Resolved(
            entry: .image(NSImage(cgImage: image, size: NSSize(width: size.width / 2, height: size.height / 2)), file: file, isAnimated: false),
            cost: image.bytesPerRow * image.height
        )
    }

    /// The video's display size in points, at 2x like an image.
    private nonisolated static func videoSize(_ file: URL) async -> CGSize? {
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform)
        else { return nil }
        let size = natural.applying(transform)
        let width = abs(size.width), height = abs(size.height)
        guard width > 0, height > 0 else { return nil }
        return CGSize(width: width / 2, height: height / 2)
    }
}

/// Opens media outside Plume, off the main thread because `NSWorkspace`
/// blocks its caller while Launch Services starts the app.
nonisolated enum RemoteMediaOpener {
    /// In the default viewer for images, named explicitly so the file's
    /// extension never picks the app.
    static func openImage(_ file: URL) {
        Task.detached(priority: .userInitiated) {
            let viewer = NSWorkspace.shared.urlForApplication(toOpen: .image)
                ?? URL(fileURLWithPath: "/System/Applications/Preview.app")
            NSWorkspace.shared.open([file], withApplicationAt: viewer, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Only `http(s)`: a link in someone else's markdown never opens a file
    /// or an app.
    static func openInBrowser(_ link: String) {
        guard case let .remote(url)? = RemoteMediaLocation(link) else { return }
        Task.detached(priority: .userInitiated) { NSWorkspace.shared.open(url) }
    }
}
