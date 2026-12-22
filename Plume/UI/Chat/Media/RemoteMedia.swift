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
    /// `videoByteLimit` caps a video; an image is always capped at
    /// `RemoteMediaLimits.imageBytes`. Past either it throws
    /// `RemoteMediaTooLarge`.
    func fetch(_ url: URL, videoByteLimit: Int64) async throws -> RemoteMediaFile
    /// What an earlier fetch left on disk, without touching the network.
    func cachedFile(for url: URL) -> RemoteMediaFile?
}

nonisolated struct RemoteMediaFile: Sendable {
    let file: URL
    /// The response's content type, or nil for a cached file, whose extension
    /// says the same thing.
    var mimeType: String?
    /// Whether this fetch wrote the file, rather than finding it cached.
    var isNew = false
}

nonisolated struct RemoteMediaError: Error {
    let message: String
}

nonisolated struct RemoteMediaHTTPError: Error {
    let status: Int
}

nonisolated struct RemoteMediaTooLarge: Error {
    /// The response's `Content-Length`, when it sent one.
    let bytes: Int64?
    let isVideo: Bool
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
    /// Fails closed: markdown reads local files only where a view opts in,
    /// as the chat does.
    @Entry var markdownSourceTrust: MarkdownSourceTrust = .forge
}

/// Where a media reference points, or nil for one Plume won't load.
nonisolated enum RemoteMediaLocation: Equatable {
    case remote(URL)
    case file(URL)

    /// `http(s)` loads over the network, `file://`, an absolute path and
    /// `~/` load from disk. A protocol-relative `//host/path` is `https`, as
    /// GitHub reads it. Any other scheme, and a relative path, which has
    /// nothing to be relative to, are refused.
    init?(_ source: String) {
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") {
            self.init("https:" + trimmed)
            return
        }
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
        case "file":
            guard url.host == nil || url.host?.isEmpty == true || url.host?.lowercased() == "localhost" else { return nil }
            self = .file(url)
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

    /// Paths whose mere lookup can mount a network share. Checked on the
    /// string, before anything asks the file system about them.
    static func isAutomountPath(_ url: URL) -> Bool {
        let path = url.standardized.path.lowercased()
        return ["/net", "/network", "/home", "/volumes"].contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// The regular file a local `source` names. A raw path is read literally
    /// first, and percent-decoded only when nothing is there, since a file
    /// name may itself contain `%20`. A `file://` URL is already decoded.
    static func existingFile(_ url: URL, source: String) -> URL? {
        if isRegularFile(url) { return url }
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/"),
              trimmed.range(of: "%[0-9A-Fa-f]{2}", options: .regularExpression) != nil,
              let decoded = trimmed.removingPercentEncoding,
              case let .file(decodedURL)? = RemoteMediaLocation(decoded),
              isRegularFile(decodedURL)
        else { return nil }
        return decodedURL
    }

    /// Whether `url` itself is a regular file, not following a final symlink,
    /// so a FIFO or a device is never opened.
    static func isRegularFile(_ url: URL) -> Bool {
        guard !isAutomountPath(url) else { return false }
        var status = stat()
        guard lstat(url.standardized.path, &status) == 0 else { return false }
        return status.st_mode & S_IFMT == S_IFREG
    }
}

/// Which file a local path held, when it last changed and how long it was.
/// A rewrite that keeps all of them, the same inode included, reads as
/// unchanged.
nonisolated struct LocalFileStamp: Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let size: Int64

    /// Not following a final symlink, like `RemoteMediaLocation.isRegularFile`.
    init?(_ file: URL) {
        var status = stat()
        guard lstat(file.standardized.path, &status) == 0 else { return nil }
        device = Int64(status.st_dev)
        inode = UInt64(status.st_ino)
        modifiedSeconds = Int(status.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int(status.st_mtimespec.tv_nsec)
        size = Int64(status.st_size)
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
        case nil:
            return .refuse
        case let .file(url):
            return trust == .local && !RemoteMediaLocation.isAutomountPath(url) ? .load : .refuse
        case let .remote(url):
            // App Transport Security refuses plain `http` anyway.
            guard url.scheme?.lowercased() == "https" else { return .refuse }
            return autoLoads(url) ? .load : .askFirst(host: url.host ?? url.absoluteString)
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
    /// never plain `http`, and never a path with dot segments a server
    /// could resolve elsewhere.
    static func authorizes(_ url: URL?) -> Bool {
        guard let url else { return false }
        return MarkdownMedia.isGitHubAttachment(url)
    }

    /// The request a redirect leads to, or nil to refuse it.
    ///
    /// The token is dropped unless the new URL qualifies on its own: GitHub
    /// redirects an attachment to signed storage, which must never see it. A
    /// load that started on its own may only go where `isAllowedRedirect`
    /// says, judged against where it started rather than the last hop; one
    /// the user asked for may go to any `https` URL.
    static func redirected(_ request: URLRequest, from original: URL?) -> URLRequest? {
        guard let url = request.url, url.scheme?.lowercased() == "https" else { return nil }
        if let original, autoLoads(original), !isAllowedRedirect(url) { return nil }
        var request = request
        if !authorizes(url) {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private static func isPlainHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil && MarkdownMedia.hasPlainPath(url)
    }
}

/// The largest download Plume keeps, by what the response says it is.
nonisolated enum RemoteMediaLimits {
    static let imageBytes: Int64 = 50 << 20
    static let videoBytes: Int64 = 500 << 20
    /// A video larger than this waits for a click rather than downloading
    /// on its own.
    static let automaticVideoBytes: Int64 = 50 << 20
    /// The most pixels an image's header may claim before it is refused
    /// undecoded, since a small, compressible file can claim far more than
    /// fits in memory.
    static let maxImagePixels = 100_000_000
    /// Beyond this an animation draws its first frame only.
    static let maxAnimationBytes = 100 << 20

    struct Caps: Sendable {
        var image: Int64 = imageBytes
        var video: Int64 = videoBytes

        func cap(mimeType: String?) -> Int64 {
            mimeType?.lowercased().hasPrefix("video/") == true ? video : image
        }

        /// `expected` is the response's `Content-Length`, or -1 when it
        /// sent none.
        func exceeds(mimeType: String?, expected: Int64, received: Int64) -> Bool {
            let cap = cap(mimeType: mimeType)
            return expected > cap || received > cap
        }
    }

    enum ImageBudget: Equatable {
        case refuse
        case still
        case animate(bytes: Int)
    }

    /// How to decode an image whose header claims `frames` of
    /// `width` × `height`, in overflow-safe arithmetic.
    static func budget(frames: Int, width: Int, height: Int) -> ImageBudget {
        guard width > 0, height > 0 else { return .refuse }
        let (pixels, pixelsOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelsOverflow, pixels <= maxImagePixels else { return .refuse }
        guard frames > 1 else { return .still }
        let (frameBytes, frameOverflow) = pixels.multipliedReportingOverflow(by: 4)
        let (total, totalOverflow) = frameBytes.multipliedReportingOverflow(by: frames)
        guard !frameOverflow, !totalOverflow, total <= maxAnimationBytes else { return .still }
        return .animate(bytes: total)
    }
}

/// Supplies the token a GitHub attachment request carries.
nonisolated protocol GitHubTokenProviding: Sendable {
    func value() async -> String?
    /// Forgets `token` after GitHub refused it, so the next `value()` asks
    /// again.
    func invalidate(_ token: String) async
}

/// The user's `gh` token for github.com, kept only in memory.
///
/// A lookup's answer stands for `lookupLifetime`, found or not, so being
/// signed out of `gh` doesn't run it for every attachment, and signing in
/// mid-session works within a minute.
actor GitHubAuthToken: GitHubTokenProviding {
    static let shared = GitHubAuthToken()
    static let lookupLifetime: TimeInterval = 60

    private let lookUp: @Sendable () async -> String?
    private let now: @Sendable () -> Date
    private var token: String?
    private var lookedUp: Date?
    private var lookup: Task<String?, Never>?

    init(
        lookUp: @escaping @Sendable () async -> String? = GitHubAuthToken.ghToken,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.lookUp = lookUp
        self.now = now
    }

    func value() async -> String? {
        if let token { return token }
        if let lookup { return await lookup.value }
        if isFresh { return nil }
        let task = Task { await lookUp() }
        lookup = task
        let found = await task.value
        lookup = nil
        token = found
        lookedUp = now()
        return found
    }

    /// Ignored while the token is fresh: GitHub refuses a good token for a
    /// repository the user can't see, and each such attachment must not run
    /// `gh` again.
    func invalidate(_ token: String) {
        guard self.token == token, !isFresh else { return }
        self.token = nil
        lookedUp = nil
    }

    private var isFresh: Bool {
        lookedUp.map { now().timeIntervalSince($0) < Self.lookupLifetime } ?? false
    }

    nonisolated static func ghToken() async -> String? {
        guard let data = try? await GHCommand.run(
            arguments: ["auth", "token", "--hostname", "github.com"],
            in: NSHomeDirectory(),
            timeout: .seconds(10)
        ) else { return nil }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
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
    static let allowedExtensions: Set<String> = [
        "png", "jpg", "gif", "heic", "webp", "tiff", "bmp", "svg", "mp4", "mov", "m4v",
    ]
    static let sizeLimit: Int64 = 1 << 30
    /// An entry used this recently is never evicted, so a view showing it
    /// keeps its file.
    static let recentUse: TimeInterval = 600

    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches
            .appending(path: Bundle.main.bundleIdentifier ?? "com.ryanmoelter.Plume", directoryHint: .isDirectory)
            .appending(path: "remote-media", directoryHint: .isDirectory)
    }

    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Serializes every change to a key folder with eviction's decision to
    /// delete it, so eviction never removes an entry stored or used after
    /// its scan.
    private static let lock = NSLock()

    /// One folder per URL holding one `media.<ext>`. A hit counts as a use
    /// for eviction.
    static func cachedFile(for url: URL, in directory: URL = directory) -> URL? {
        let folder = directory.appending(path: key(for: url), directoryHint: .isDirectory)
        return lock.withLock {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            guard let file = files.first(where: {
                $0.lastPathComponent.hasPrefix("media.") && allowedExtensions.contains($0.pathExtension)
            }) else { return nil }
            markUsed(file)
            return file
        }
    }

    static func touch(_ file: URL) {
        lock.withLock { markUsed(file) }
    }

    private static func markUsed(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    }

    /// Where downloads wait before they are published into a key folder.
    /// Eviction never counts or deletes a dot folder as an entry.
    static func stagingFolder(in directory: URL) -> URL {
        directory.appending(path: ".staging", directoryHint: .isDirectory)
    }

    /// Moves `temporary` into the cache. It is staged outside every key
    /// folder, then renamed into place over the old file, so a reader never
    /// sees half of one.
    static func store(_ temporary: URL, for url: URL, fileExtension: String, in directory: URL = directory) throws -> URL {
        guard allowedExtensions.contains(fileExtension) else {
            throw RemoteMediaError(message: "unsupported media type \(fileExtension)")
        }
        let staging = stagingFolder(in: directory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let staged = staging.appending(path: UUID().uuidString)
        try FileManager.default.moveItem(at: temporary, to: staged)
        let folder = directory.appending(path: key(for: url), directoryHint: .isDirectory)
        let destination = folder.appending(path: "media.\(fileExtension)")
        return try lock.withLock {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                throw error
            }
            guard rename(staged.path, destination.path) == 0 else {
                let code = errno
                try? FileManager.default.removeItem(at: staged)
                throw RemoteMediaError(message: "could not store media: errno \(code)")
            }
            markUsed(destination)
            let others = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for other in others where other.lastPathComponent != destination.lastPathComponent {
                try? FileManager.default.removeItem(at: other)
            }
            return destination
        }
    }

    /// The extension for bytes the response called `mimeType`, or nil for
    /// anything outside `allowedExtensions`. A video is taken at the
    /// server's word, since AVFoundation reads its own container; an image
    /// is sniffed.
    static func fileExtension(mimeType: String?, sniffing file: URL) -> String? {
        let mime = mimeType?.lowercased()
        switch mime {
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        default: break
        }
        if mime?.hasPrefix("video/") == true { return nil }
        if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
           let identifier = CGImageSourceGetType(source) as String?,
           let type = UTType(identifier) {
            let known: [(UTType, String)] = [
                (.png, "png"), (.jpeg, "jpg"), (.gif, "gif"), (.heic, "heic"), (.webP, "webp"), (.tiff, "tiff"), (.bmp, "bmp"),
            ]
            if let match = known.first(where: { type.conforms(to: $0.0) }) { return match.1 }
        }
        return looksLikeSVG(file) ? "svg" : nil
    }

    /// ImageIO reads no SVG, so its text is sniffed: an `<svg` element near
    /// the start, and no HTML document around it.
    static func looksLikeSVG(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 1024) else { return false }
        let text = String(decoding: head, as: UTF8.self).lowercased()
        return text.contains("<svg") && !text.contains("<html")
    }

    /// Removes the least recently used entries until the cache fits `limit`.
    /// An entry in `protected`, a folder name, or used within `recentUse`
    /// stays whatever its size.
    ///
    /// The scan runs unlocked. Each deletion re-reads its entry under the
    /// lock first and skips one used since the scan. `beforeDelete` runs
    /// between the two, for tests.
    static func evict(
        in directory: URL = directory,
        limit: Int64 = sizeLimit,
        protected: Set<String> = [],
        now: Date = Date(),
        beforeDelete: (URL) -> Void = { _ in }
    ) {
        removeAbandonedStaging(in: directory, now: now)
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var entries = folders
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .map { folder in (folder: folder, usage: usage(of: folder)) }
        var total = entries.reduce(0) { $0 + $1.usage.size }
        entries.sort { $0.usage.used < $1.usage.used }
        for entry in entries where total > limit {
            if protected.contains(entry.folder.lastPathComponent) || now.timeIntervalSince(entry.usage.used) < recentUse { continue }
            beforeDelete(entry.folder)
            let deleted = lock.withLock {
                guard usage(of: entry.folder).used == entry.usage.used else { return false }
                try? FileManager.default.removeItem(at: entry.folder)
                return true
            }
            if deleted { total -= entry.usage.size }
        }
    }

    private static func usage(of folder: URL) -> (size: Int64, used: Date) {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        var size: Int64 = 0
        var used = Date.distantPast
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            size += Int64(values?.fileSize ?? 0)
            used = max(used, values?.contentModificationDate ?? .distantPast)
        }
        return (size, used)
    }

    /// Staged downloads a crash left behind. A live one is seconds old.
    private static func removeAbandonedStaging(in directory: URL, now: Date) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let staged = (try? FileManager.default.contentsOfDirectory(
            at: stagingFolder(in: directory), includingPropertiesForKeys: keys
        )) ?? []
        for file in staged {
            let modified = (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > recentUse { try? FileManager.default.removeItem(at: file) }
        }
    }
}

/// Runs disk cache eviction one scan at a time. A request while a scan runs
/// queues a single rerun, with the newest protected set, however many
/// requests arrive.
nonisolated final class RemoteMediaEviction: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var pending: Set<String>?
    private let scan: @Sendable (Set<String>) -> Void

    init(scan: @escaping @Sendable (Set<String>) -> Void = { RemoteMediaDiskCache.evict(protected: $0) }) {
        self.scan = scan
    }

    var isIdle: Bool { lock.withLock { !running } }

    func request(protected: Set<String>) {
        let starts = lock.withLock {
            if running {
                pending = protected
                return false
            }
            running = true
            return true
        }
        guard starts else { return }
        Task.detached(priority: .background) { [self] in
            var next: Set<String>? = protected
            while let current = next {
                scan(current)
                next = lock.withLock {
                    defer { pending = nil }
                    if pending == nil { running = false }
                    return pending
                }
            }
        }
    }
}

/// Fetches over `URLSession`, sending the GitHub token only where
/// `RemoteMediaPolicy` allows, checking every redirect, and aborting a
/// download past its cap.
nonisolated final class URLSessionMediaFetcher: RemoteMediaFetching {
    private let downloader: MediaDownloader
    private let directory: URL
    private let tokens: any GitHubTokenProviding
    private let imageByteLimit: Int64

    init(
        configuration: URLSessionConfiguration = .ephemeral,
        directory: URL = RemoteMediaDiskCache.directory,
        tokens: any GitHubTokenProviding = GitHubAuthToken.shared,
        imageByteLimit: Int64 = RemoteMediaLimits.imageBytes
    ) {
        downloader = MediaDownloader(configuration: configuration)
        self.directory = directory
        self.tokens = tokens
        self.imageByteLimit = imageByteLimit
    }

    func cachedFile(for url: URL) -> RemoteMediaFile? {
        RemoteMediaDiskCache.cachedFile(for: url, in: directory).map { RemoteMediaFile(file: $0) }
    }

    /// A token GitHub refuses is dropped and the fetch tried once more if a
    /// fresh lookup finds a different one, so a rotated token doesn't fail
    /// every attachment until relaunch.
    func fetch(_ url: URL, videoByteLimit: Int64) async throws -> RemoteMediaFile {
        if let cached = cachedFile(for: url) { return cached }
        let caps = RemoteMediaLimits.Caps(image: imageByteLimit, video: videoByteLimit)
        var token = RemoteMediaPolicy.authorizes(url) ? await tokens.value() : nil
        var retried = false
        while true {
            var request = URLRequest(url: url)
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            do {
                return try await download(request, caps: caps, for: url)
            } catch let error as RemoteMediaHTTPError where [401, 403, 404].contains(error.status) && token != nil && !retried {
                retried = true
                let refused = token!
                await tokens.invalidate(refused)
                guard let fresh = await tokens.value(), fresh != refused else { throw error }
                token = fresh
            }
        }
    }

    private func download(_ request: URLRequest, caps: RemoteMediaLimits.Caps, for url: URL) async throws -> RemoteMediaFile {
        let (temporary, response) = try await downloader.download(request, caps: caps)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let fileExtension = RemoteMediaDiskCache.fileExtension(mimeType: response.mimeType, sniffing: temporary) else {
            throw RemoteMediaError(message: "unsupported media type \(response.mimeType ?? "unknown")")
        }
        let file = try RemoteMediaDiskCache.store(temporary, for: url, fileExtension: fileExtension, in: directory)
        return RemoteMediaFile(file: file, mimeType: response.mimeType, isNew: true)
    }
}

/// Streams a response to a temporary file, so the size cap applies to bytes
/// as they arrive rather than to a finished download.
nonisolated final class MediaDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Transfer {
        let file: URL
        let handle: FileHandle
        let caps: RemoteMediaLimits.Caps
        let continuation: CheckedContinuation<(URL, URLResponse), Error>
        var received: Int64 = 0
        var response: URLResponse?
        var failure: Error?

        init(file: URL, handle: FileHandle, caps: RemoteMediaLimits.Caps, continuation: CheckedContinuation<(URL, URLResponse), Error>) {
            self.file = file
            self.handle = handle
            self.caps = caps
            self.continuation = continuation
        }
    }

    /// Where one download stands, read and written only under `lock`, so a
    /// cancel knows whether a transfer will answer the continuation for it.
    nonisolated private final class Progress: @unchecked Sendable {
        enum Phase {
            case waiting
            case cancelledBeforeStart
            case started
        }

        var phase = Phase.waiting
    }

    private let lock = NSLock()
    /// Only transfers that have started and not yet completed.
    private var transfers: [Int: Transfer] = [:]
    private var session: URLSession!

    var liveTransfers: Int { lock.withLock { transfers.count } }

    init(configuration: URLSessionConfiguration = .ephemeral) {
        super.init()
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func download(_ request: URLRequest, caps: RemoteMediaLimits.Caps) async throws -> (URL, URLResponse) {
        let file = FileManager.default.temporaryDirectory.appending(path: "plume-media-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: file)
        else { throw RemoteMediaError(message: "could not create a download file") }
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let progress = Progress()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // A cancel before the start finds no transfer to finish, so
                // the continuation is answered here.
                let started = lock.withLock {
                    guard progress.phase == .waiting else { return false }
                    progress.phase = .started
                    transfers[id] = Transfer(file: file, handle: handle, caps: caps, continuation: continuation)
                    return true
                }
                guard started else {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: file)
                    continuation.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: {
            lock.withLock {
                if progress.phase == .waiting { progress.phase = .cancelledBeforeStart }
            }
            task.cancel()
        }
    }

    private func transfer(for task: URLSessionTask) -> Transfer? {
        lock.withLock { transfers[task.taskIdentifier] }
    }

    private static func tooLarge(_ response: URLResponse?) -> RemoteMediaTooLarge {
        let expected = response?.expectedContentLength ?? -1
        return RemoteMediaTooLarge(
            bytes: expected > 0 ? expected : nil,
            isVideo: response?.mimeType?.lowercased().hasPrefix("video/") == true
        )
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
            transfer.failure = RemoteMediaHTTPError(status: status)
        } else if transfer.caps.exceeds(mimeType: response.mimeType, expected: response.expectedContentLength, received: 0) {
            transfer.failure = Self.tooLarge(response)
        }
        completionHandler(transfer.failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask), transfer.failure == nil else { return }
        transfer.received += Int64(data.count)
        if transfer.caps.exceeds(mimeType: transfer.response?.mimeType, expected: -1, received: transfer.received) {
            transfer.failure = Self.tooLarge(transfer.response)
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
        /// A video too large to download without asking, with its size when
        /// the server said.
        case largeVideo(bytes: Int64?)
        case failed

        var file: URL? {
            switch self {
            case let .image(_, file, _), let .video(file, _): file
            case .largeVideo, .failed: nil
            }
        }
    }

    /// Whether an entry can go stale behind Plume's back.
    nonisolated enum Freshness: Equatable, Sendable {
        case settled
        /// A local file, decoded when it read as `stamp`, or nil when there
        /// was no readable file. A view checks it again on every mount.
        case local(LocalFileStamp?)
    }

    struct Resolved {
        let entry: Entry
        /// Decoded bytes, for the memory cache's cost.
        let cost: Int
        /// Whether resolving it wrote a new file to the disk cache.
        var wroteFile = false
        var freshness = Freshness.settled
    }

    struct Cached {
        let entry: Entry
        let freshness: Freshness
    }

    /// A failure is retried once it is this old, so a remount after a
    /// network blip or a `gh auth login` loads.
    static let failureLifetime: TimeInterval = 30
    static let memoryCostLimit = 150 << 20
    /// Twice the widest the column draws an image, for a Retina screen.
    private nonisolated static let maxPixelSize = 1600
    /// How often a memory hit refreshes its file's use on disk.
    private static let touchInterval: TimeInterval = 300

    private final class Box {
        let entry: Entry
        let freshness: Freshness
        let stored: Date
        /// When the load that produced it started, so a slower, older load
        /// never replaces it.
        let generation: Int

        init(entry: Entry, freshness: Freshness, stored: Date, generation: Int) {
            self.entry = entry
            self.freshness = freshness
            self.stored = stored
            self.generation = generation
        }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = memoryCostLimit
        return cache
    }()
    /// A download shared by every view loading the same media. It is
    /// cancelled once no view waits on it, and a cancelled one resolves to
    /// nil, so it never caches a failure.
    private final class Flight {
        let task: Task<Resolved?, Never>
        let generation: Int
        var waiters = 0
        var completed = false

        init(task: Task<Resolved?, Never>, generation: Int) {
            self.task = task
            self.generation = generation
        }
    }

    private final class Waiter {
        var released = false
    }

    private static var inFlight: [String: Flight] = [:]
    private static let eviction = RemoteMediaEviction()
    /// The cache folders of entries loaded this session, which eviction
    /// leaves alone, and when each was last touched on disk.
    private static var liveFiles: [String: Date] = [:]
    static var fetcher: any RemoteMediaFetching = defaultFetcher()
    private static var latestGeneration = 0

    private static func nextGeneration() -> Int {
        latestGeneration += 1
        return latestGeneration
    }

    static func cached(_ media: MarkdownMedia, now: Date = Date()) -> Entry? {
        cachedEntry(media, now: now)?.entry
    }

    /// What a view mounting now draws first, and whether it must check it.
    static func cachedEntry(_ media: MarkdownMedia, now: Date = Date()) -> Cached? {
        guard let box = cache.object(forKey: media.source as NSString) else { return nil }
        if case .failed = box.entry, now.timeIntervalSince(box.stored) > failureLifetime {
            cache.removeObject(forKey: media.source as NSString)
            return nil
        }
        if let file = box.entry.file { recordUse(file, now: now) }
        return Cached(entry: box.entry, freshness: box.freshness)
    }

    /// Reads a local file again if it no longer matches `stamp`, off the main
    /// thread. Nil when it still matches.
    static func revalidate(_ media: MarkdownMedia, against stamp: LocalFileStamp?) async -> Cached? {
        let generation = nextGeneration()
        let resolved = await Task.detached(priority: .userInitiated) { () -> Resolved? in
            guard case let .file(url)? = RemoteMediaLocation(media.source) else { return nil }
            let current = RemoteMediaLocation.existingFile(url, source: media.source).flatMap(LocalFileStamp.init)
            guard current != stamp else { return nil }
            return await resolveLocal(url, media: media)
        }.value
        guard let resolved else { return nil }
        remember(resolved, for: media, generation: generation)
        return Cached(entry: resolved.entry, freshness: resolved.freshness)
    }

    /// The folder names eviction must keep.
    static var protectedFolders: Set<String> {
        Set(liveFiles.keys.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent })
    }

    private static let cacheDirectoryPath = RemoteMediaDiskCache.directory.path

    /// Only the cache's own files: a local image's date is the user's.
    private static func recordUse(_ file: URL, now: Date) {
        guard file.path.hasPrefix(cacheDirectoryPath) else { return }
        if let touched = liveFiles[file.path], now.timeIntervalSince(touched) < touchInterval { return }
        record(file.path, at: now, in: &liveFiles)
        Task.detached(priority: .background) { RemoteMediaDiskCache.touch(file) }
    }

    nonisolated static let maxLiveFiles = 4096

    /// Records a use of `path`, making room by forgetting the entry used
    /// longest ago.
    nonisolated static func record(_ path: String, at now: Date, in live: inout [String: Date], limit: Int = maxLiveFiles) {
        if live[path] == nil, live.count >= limit, let oldest = live.min(by: { $0.value < $1.value })?.key {
            live[oldest] = nil
        }
        live[path] = now
    }

    /// Loads `media` regardless of `RemoteMediaPolicy`; the caller has
    /// already decided it may. `allowsLargeVideo` lifts a video's cap from
    /// the automatic one to the most Plume will download.
    static func load(_ media: MarkdownMedia, trust: MarkdownSourceTrust, allowsLargeVideo: Bool = false) async -> Entry {
        if let cached = cached(media) {
            if case .largeVideo = cached, allowsLargeVideo {} else { return cached }
        }
        let key = flightKey(media.source, allowsLargeVideo: allowsLargeVideo)
        let flight: Flight
        if let running = inFlight[key] {
            flight = running
        } else {
            let fetcher = fetcher
            let limit = allowsLargeVideo ? RemoteMediaLimits.videoBytes : RemoteMediaLimits.automaticVideoBytes
            flight = Flight(task: Task.detached(priority: .userInitiated) {
                let resolved = await resolve(media, fetcher: fetcher, allowsLocalFiles: trust == .local, videoByteLimit: limit)
                return Task.isCancelled ? nil : resolved
            }, generation: nextGeneration())
            inFlight[key] = flight
        }
        flight.waiters += 1
        let waiter = Waiter()
        let resolved = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            Task { @MainActor in release(waiter, from: flight, key: key) }
        }
        complete(flight, with: resolved, key: key, media: media)
        release(waiter, from: flight, key: key)
        return resolved?.entry ?? .failed
    }

    /// How many loads wait on the download for `source`.
    static func waiters(for source: String, allowsLargeVideo: Bool = false) -> Int {
        inFlight[flightKey(source, allowsLargeVideo: allowsLargeVideo)]?.waiters ?? 0
    }

    private static func flightKey(_ source: String, allowsLargeVideo: Bool) -> String {
        source + (allowsLargeVideo ? "#large" : "")
    }

    /// Every waiter calls this with the same result; only the first keeps it.
    private static func complete(_ flight: Flight, with resolved: Resolved?, key: String, media: MarkdownMedia) {
        if inFlight[key] === flight { inFlight[key] = nil }
        guard !flight.completed else { return }
        flight.completed = true
        guard let resolved else { return }
        remember(resolved, for: media, generation: flight.generation)
        if resolved.wroteFile { eviction.request(protected: protectedFolders) }
    }

    private static func release(_ waiter: Waiter, from flight: Flight, key: String) {
        guard !waiter.released else { return }
        waiter.released = true
        flight.waiters -= 1
        guard flight.waiters == 0, !flight.completed else { return }
        flight.task.cancel()
        if inFlight[key] === flight { inFlight[key] = nil }
    }

    /// What an earlier load left in memory or on disk, decoded without
    /// touching the network: media that waits for a click shows at once if
    /// the user already asked for it.
    static func loadCached(_ media: MarkdownMedia) async -> Entry? {
        if let cached = cached(media) { return cached }
        guard case let .remote(url)? = RemoteMediaLocation(media.source) else { return nil }
        let fetcher = fetcher
        let generation = nextGeneration()
        let resolved = await Task.detached(priority: .userInitiated) { () -> Resolved? in
            guard let file = fetcher.cachedFile(for: url) else { return nil }
            return await resolveFile(file.file, mimeType: file.mimeType, for: media)
        }.value
        guard let resolved, resolved.entry.file != nil else { return nil }
        remember(resolved, for: media, generation: generation)
        return resolved.entry
    }

    private static func remember(_ resolved: Resolved, for media: MarkdownMedia, generation: Int) {
        let key = media.source as NSString
        if let existing = cache.object(forKey: key), existing.generation > generation { return }
        let box = Box(entry: resolved.entry, freshness: resolved.freshness, stored: Date(), generation: generation)
        cache.setObject(box, forKey: key, cost: resolved.cost)
        if let file = resolved.entry.file { recordUse(file, now: Date()) }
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

    nonisolated static func resolve(
        _ media: MarkdownMedia,
        fetcher: any RemoteMediaFetching,
        allowsLocalFiles: Bool,
        videoByteLimit: Int64 = RemoteMediaLimits.automaticVideoBytes
    ) async -> Resolved {
        let failed = Resolved(entry: .failed, cost: 1)
        switch RemoteMediaLocation(media.source) {
        case nil:
            return failed
        case let .file(url):
            guard allowsLocalFiles else { return failed }
            return await resolveLocal(url, media: media)
        case let .remote(url):
            do {
                let fetched = try await fetcher.fetch(url, videoByteLimit: videoByteLimit)
                var resolved = await resolveFile(fetched.file, mimeType: fetched.mimeType, for: media)
                resolved.wroteFile = fetched.isNew
                return resolved
            } catch let tooLarge as RemoteMediaTooLarge where tooLarge.isVideo && videoByteLimit < RemoteMediaLimits.videoBytes {
                return Resolved(entry: .largeVideo(bytes: tooLarge.bytes), cost: 1)
            } catch {
                Log.app.info("Remote media failed to load: \(error.localizedDescription, privacy: .public)")
                return failed
            }
        }
    }

    /// The stamp is read before decoding, so a write during the decode
    /// leaves it stale and the next mount reads the file again.
    private nonisolated static func resolveLocal(_ url: URL, media: MarkdownMedia) async -> Resolved {
        guard let file = RemoteMediaLocation.existingFile(url, source: media.source) else {
            return Resolved(entry: .failed, cost: 1, freshness: .local(nil))
        }
        let stamp = LocalFileStamp(file)
        var resolved = await resolveFile(file, mimeType: nil, for: media)
        resolved.freshness = .local(stamp)
        return resolved
    }

    /// `media` sizes an SVG's raster; without it the SVG's own size does.
    nonisolated static func resolveFile(_ file: URL, mimeType: String?, for media: MarkdownMedia? = nil) async -> Resolved {
        let failed = Resolved(entry: .failed, cost: 1)
        let fileExtension = file.pathExtension.lowercased()
        if MarkdownMedia.unplayableVideoExtensions.contains(fileExtension) { return failed }
        let isVideo = mimeType?.lowercased().hasPrefix("video/") == true
            || MarkdownMedia.videoExtensions.contains(fileExtension)
        if isVideo {
            return Resolved(entry: .video(file, naturalSize: await videoSize(file)), cost: 1)
        }
        return decodedImage(file, for: media) ?? failed
    }

    /// Points at 2x, so a Retina capture draws at the size it was taken.
    ///
    /// The header is read first: an image claiming more than
    /// `RemoteMediaLimits.maxImagePixels` is refused undecoded. A GIF or PNG
    /// with several frames loads whole so it can animate, within the
    /// animation budget; anything else is downsampled to `maxPixelSize`, or
    /// keeps every pixel when that is nil.
    nonisolated static func decodedImage(
        _ file: URL, for media: MarkdownMedia? = nil, maxPixelSize: Int? = Self.maxPixelSize, svgScale: CGFloat = 2
    ) -> Resolved? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return decodedSVG(file, for: media, scale: svgScale) }
        let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let budget = RemoteMediaLimits.budget(frames: CGImageSourceGetCount(source), width: pixelWidth, height: pixelHeight)
        if budget == .refuse { return nil }
        if case let .animate(bytes) = budget, type.conforms(to: .gif) || type.conforms(to: .png),
           let image = NSImage(contentsOf: file) {
            image.size = NSSize(width: CGFloat(pixelWidth) / 2, height: CGFloat(pixelHeight) / 2)
            return Resolved(entry: .image(image, file: file, isAnimated: true), cost: bytes)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize ?? max(pixelWidth, pixelHeight),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // The original's size, not the thumbnail's, so a large image keeps
        // its natural size and only its pixels are reduced.
        let width = CGFloat(pixelWidth), height = CGFloat(pixelHeight)
        let rotated = image.width > image.height && height > width || image.width < image.height && width > height
        let size = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        return Resolved(
            entry: .image(NSImage(cgImage: image, size: NSSize(width: size.width / 2, height: size.height / 2)), file: file, isAnimated: false),
            cost: image.bytesPerRow * image.height
        )
    }

    /// The longest side, in pixels, of an SVG's raster.
    nonisolated static let maxSVGPixels: CGFloat = 4096

    /// SVG draws at its own size in points; it has no pixels to halve. It is
    /// rasterized once, here, off the main thread, at `scale` times the size it
    /// draws, so SwiftUI draws a bitmap instead of rendering the vector on
    /// every frame. Nothing bounds how long rasterizing takes; off the main
    /// thread that only slows the load.
    private nonisolated static func decodedSVG(_ file: URL, for media: MarkdownMedia?, scale: CGFloat) -> Resolved? {
        guard file.pathExtension.lowercased() == "svg" || RemoteMediaDiskCache.looksLikeSVG(file),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              data.count <= Int(RemoteMediaLimits.imageBytes),
              let vector = NSImage(data: data),
              vector.size.width > 0, vector.size.height > 0,
              vector.size.width * vector.size.height <= CGFloat(RemoteMediaLimits.maxImagePixels)
        else { return nil }
        let natural = vector.size
        let display = media?.displaySize(natural: natural) ?? natural
        guard let raster = rasterized(vector, pixels: svgRasterPixels(for: display, scale: scale)) else { return nil }
        let image = NSImage(cgImage: raster, size: natural)
        return Resolved(entry: .image(image, file: file, isAnimated: false), cost: raster.bytesPerRow * raster.height)
    }

    nonisolated static func svgRasterPixels(for display: CGSize, scale: CGFloat = 2) -> CGSize {
        var width = display.width * scale, height = display.height * scale
        let longest = max(width, height)
        if longest > maxSVGPixels {
            width *= maxSVGPixels / longest
            height *= maxSVGPixels / longest
        }
        return CGSize(width: max(1, width.rounded()), height: max(1, height.rounded()))
    }

    private nonisolated static func rasterized(_ image: NSImage, pixels: CGSize) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: Int(pixels.width),
                  height: Int(pixels.height),
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(origin: .zero, size: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// The video's display size in points, at 2x like an image.
    nonisolated static func videoSize(_ file: URL) async -> CGSize? {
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
