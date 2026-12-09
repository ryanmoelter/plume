import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import os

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

/// Which requests carry the user's GitHub token.
nonisolated enum RemoteMediaAuth {
    /// Only GitHub's own attachment URLs, which 404 without it for a private
    /// repository. Never another host, `api.github.com` included, and never
    /// plain `http`.
    static func authorizes(_ url: URL?) -> Bool {
        guard let url else { return false }
        return MarkdownMedia.isGitHubAttachment(url)
    }

    /// The request a redirect leads to, with the token dropped unless the
    /// new URL qualifies on its own. GitHub redirects an attachment to a
    /// signed storage URL, which must never see the token. Nil refuses a
    /// redirect off `http(s)`.
    static func redirected(_ request: URLRequest) -> URLRequest? {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        var request = request
        if !authorizes(request.url) {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

/// The user's `gh` token for github.com, asked for once per launch and kept
/// only in memory.
actor GitHubAuthToken {
    static let shared = GitHubAuthToken()

    private var lookup: Task<String?, Never>?

    func value() async -> String? {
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
        return await task.value
    }
}

/// Remote media on disk, under the user's caches folder and keyed by a hash
/// of the URL, so a relaunch doesn't download it again and a full-size image
/// has a file to open.
nonisolated enum RemoteMediaDiskCache {
    static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches
            .appending(path: Bundle.main.bundleIdentifier ?? "com.ryanmoelter.Plume", directoryHint: .isDirectory)
            .appending(path: "remote-media", directoryHint: .isDirectory)
    }

    static func key(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// One folder per URL holding the one file, so a lookup needn't know
    /// which extension the response chose.
    static func cachedFile(for url: URL, in directory: URL = directory) -> URL? {
        let folder = directory.appending(path: key(for: url), directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.first { !$0.lastPathComponent.hasPrefix(".") }
    }

    static func store(_ temporary: URL, for url: URL, fileExtension: String, in directory: URL = directory) throws -> URL {
        let folder = directory.appending(path: key(for: url), directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appending(path: "media.\(fileExtension)")
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    static func fileExtension(mimeType: String?, url: URL) -> String {
        switch mimeType?.lowercased() {
        case "image/png": return "png"
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/svg+xml": return "svg"
        case "image/heic": return "heic"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/webm": return "webm"
        default:
            let fromPath = url.pathExtension.lowercased()
            return fromPath.isEmpty ? "bin" : fromPath
        }
    }
}

/// Fetches over `URLSession`, sending the GitHub token only where
/// `RemoteMediaAuth` allows and stripping it from every redirect that
/// doesn't.
nonisolated final class URLSessionMediaFetcher: RemoteMediaFetching {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }

    func fetch(_ url: URL) async throws -> RemoteMediaFile {
        if let cached = RemoteMediaDiskCache.cachedFile(for: url) { return RemoteMediaFile(file: cached) }
        var request = URLRequest(url: url)
        if RemoteMediaAuth.authorizes(url), let token = await GitHubAuthToken.shared.value() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (temporary, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temporary)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw RemoteMediaError(message: "HTTP \(status)")
        }
        let file = try RemoteMediaDiskCache.store(
            temporary,
            for: url,
            fileExtension: RemoteMediaDiskCache.fileExtension(mimeType: response.mimeType, url: url)
        )
        return RemoteMediaFile(file: file, mimeType: response.mimeType)
    }
}

/// The completion-handler form: the async one crashes the compiler.
nonisolated private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(RemoteMediaAuth.redirected(request))
    }
}

/// Loaded media, kept in memory across remounts so a row scrolled back into
/// view draws at once rather than growing from its placeholder again.
@MainActor
enum RemoteMediaStore {
    enum Entry {
        /// `file` holds the full-size original, for opening in a viewer.
        case image(NSImage, file: URL)
        case video(URL, naturalSize: CGSize?)
        case failed
    }

    private static let limit = 48
    /// Twice the widest the column draws an image, for a Retina screen.
    private nonisolated static let maxPixelSize = 1600

    private static var cache: [String: Entry] = [:]
    private static var inFlight: [String: Task<Entry, Never>] = [:]
    static var fetcher: any RemoteMediaFetching = defaultFetcher()

    static func cached(_ media: MarkdownMedia) -> Entry? {
        cache[media.source]
    }

    static func load(_ media: MarkdownMedia) async -> Entry {
        if let cached = cache[media.source] { return cached }
        if let running = inFlight[media.source] { return await running.value }
        let fetcher = fetcher
        let task = Task.detached(priority: .userInitiated) { await resolve(media, fetcher: fetcher) }
        inFlight[media.source] = task
        let entry = await task.value
        inFlight[media.source] = nil
        if cache.count >= limit { cache.removeAll(keepingCapacity: true) }
        cache[media.source] = entry
        return entry
    }

    static func reset() {
        cache.removeAll()
    }

    private static func defaultFetcher() -> any RemoteMediaFetching {
        #if DEBUG
        if let fake = FakeRemoteMediaFetcher.fromEnvironment(ProcessInfo.processInfo.environment) { return fake }
        #endif
        return URLSessionMediaFetcher()
    }

    nonisolated static func resolve(_ media: MarkdownMedia, fetcher: any RemoteMediaFetching) async -> Entry {
        let file: URL
        var mimeType: String?
        switch RemoteMediaLocation(media.source) {
        case nil:
            return .failed
        case let .file(url):
            guard FileManager.default.fileExists(atPath: url.path) else { return .failed }
            file = url
        case let .remote(url):
            do {
                let fetched = try await fetcher.fetch(url)
                file = fetched.file
                mimeType = fetched.mimeType
            } catch {
                Log.app.info("Remote media failed to load: \(error.localizedDescription, privacy: .public)")
                return .failed
            }
        }
        let isVideo = mimeType?.lowercased().hasPrefix("video/") == true
            || media.kind == .video
            || MarkdownMedia.videoExtensions.contains(file.pathExtension.lowercased())
        if isVideo {
            return .video(file, naturalSize: await videoSize(file))
        }
        if let image = downsampled(file) {
            return .image(image, file: file)
        }
        // A bare attachment URL whose server named no type may still be a
        // video.
        if media.kind == .unknown, let size = await videoSize(file) {
            return .video(file, naturalSize: size)
        }
        return .failed
    }

    /// Points at 2x, so a Retina capture draws at the size it was taken.
    private nonisolated static func downsampled(_ file: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            // ImageIO reads no SVG; `NSImage` does.
            return file.pathExtension.lowercased() == "svg" ? NSImage(contentsOf: file) : nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // The original's size, not the thumbnail's, so a large image keeps
        // its natural size and only its pixels are reduced.
        let width = (properties[kCGImagePropertyPixelWidth] as? CGFloat) ?? CGFloat(image.width)
        let height = (properties[kCGImagePropertyPixelHeight] as? CGFloat) ?? CGFloat(image.height)
        let rotated = image.width > image.height && height > width || image.width < image.height && width > height
        let size = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        return NSImage(cgImage: image, size: NSSize(width: size.width / 2, height: size.height / 2))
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
