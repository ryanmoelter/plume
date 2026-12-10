import AppKit
import Foundation
import Testing
@testable import Plume

/// Runs `URLSessionMediaFetcher` against stubbed responses: the token goes
/// only to GitHub attachment URLs, redirects are judged against the request
/// that started the load, a refused token is replaced once and only by a
/// different one, `gh` is asked at most once a minute, and a download stops
/// at its cap.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct RemoteMediaFetcherTests {
    private static let attachment = URL(string: "https://github.com/user-attachments/assets/0f1e2d3c")!
    private static let storage = URL(string: "https://github-production-user-asset-6210df.s3.amazonaws.com/1/a.png")!

    private static func fetcher(tokens: StubTokens = StubTokens(["secret"]), imageByteLimit: Int64 = 1 << 20) -> (URLSessionMediaFetcher, URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-fetcher-test-\(UUID().uuidString)")
        return (URLSessionMediaFetcher(configuration: configuration, directory: directory, tokens: tokens, imageByteLimit: imageByteLimit), directory)
    }

    private static var png: Data { FakeRemoteMediaFetcher.png(width: 20, height: 20, label: "x")! }

    @Test func tokenGoesOnlyToAttachments() async throws {
        let (fetcher, directory) = Self.fetcher()
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .ok(Self.png, mimeType: "image/png") }

        _ = try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        _ = try await fetcher.fetch(URL(string: "https://img.shields.io/badge/a.png")!, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        _ = try await fetcher.fetch(URL(string: "https://avatars.githubusercontent.com/u/1")!, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)

        let seen = StubURLProtocol.requests
        #expect(seen.map(\.url) == [
            Self.attachment,
            URL(string: "https://img.shields.io/badge/a.png")!,
            URL(string: "https://avatars.githubusercontent.com/u/1")!,
        ])
        #expect(seen.map(\.authorization) == ["Bearer secret", nil, nil])
    }

    /// Judged against the last hop, storage isn't an automatic load, so the
    /// tracker would be allowed. Judged against the attachment, it isn't.
    @Test func redirectsAreJudgedByWhereTheLoadStarted() async throws {
        let (fetcher, directory) = Self.fetcher()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tracker = URL(string: "https://tracker.example.com/pixel.png")!
        StubURLProtocol.reset { request in
            switch request.url {
            case Self.attachment: .redirect(to: Self.storage)
            case Self.storage: .redirect(to: tracker)
            default: .ok(Self.png, mimeType: "image/png")
            }
        }

        await #expect(throws: (any Error).self) {
            try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        }
        let seen = StubURLProtocol.requests
        #expect(seen.map(\.url) == [Self.attachment, Self.storage])
        #expect(seen.map(\.authorization) == ["Bearer secret", nil])
    }

    @Test func aRedirectToStorageLoadsWithoutTheToken() async throws {
        let (fetcher, directory) = Self.fetcher()
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { request in
            request.url == Self.attachment ? .redirect(to: Self.storage) : .ok(Self.png, mimeType: "image/png")
        }

        let fetched = try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        #expect(fetched.file.pathExtension == "png")
        #expect(StubURLProtocol.requests.map(\.authorization) == ["Bearer secret", nil])
    }

    @Test func aRefusedTokenIsReplacedOnce() async throws {
        let tokens = StubTokens(["old", "new"])
        let (fetcher, directory) = Self.fetcher(tokens: tokens)
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { request in
            request.authorization == "Bearer new" ? .ok(Self.png, mimeType: "image/png") : .status(404)
        }

        _ = try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        #expect(StubURLProtocol.requests.map(\.authorization) == ["Bearer old", "Bearer new"])
        #expect(tokens.invalidated == ["old"])
    }

    @Test func aTokenRefusedTwiceFails() async throws {
        let tokens = StubTokens(["old", "new", "newer"])
        let (fetcher, directory) = Self.fetcher(tokens: tokens)
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .status(403) }

        await #expect(throws: RemoteMediaHTTPError.self) {
            try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        }
        #expect(StubURLProtocol.requests.count == 2)
    }

    @Test func anUnchangedTokenIsNotRetried() async throws {
        let tokens = StubTokens(["same", "same"])
        let (fetcher, directory) = Self.fetcher(tokens: tokens)
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .status(404) }

        await #expect(throws: RemoteMediaHTTPError.self) {
            try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        }
        #expect(StubURLProtocol.requests.count == 1)
        #expect(tokens.invalidated == ["same"])
    }

    @Test func aFailedLookupIsNotRepeatedForAMinute() async {
        let lookups = TokenLookups(answer: nil)
        let token = GitHubAuthToken(lookUp: { lookups.run() }, now: { lookups.now })

        #expect(await token.value() == nil)
        #expect(await token.value() == nil)
        #expect(lookups.count == 1)
        lookups.advance(GitHubAuthToken.lookupLifetime + 1)
        _ = await token.value()
        #expect(lookups.count == 2)
    }

    @Test func aRefusedTokenIsReadAgainAtMostOnceAMinute() async {
        let lookups = TokenLookups(answer: "token")
        let token = GitHubAuthToken(lookUp: { lookups.run() }, now: { lookups.now })

        #expect(await token.value() == "token")
        await token.invalidate("token")
        #expect(await token.value() == "token")
        #expect(lookups.count == 1)

        lookups.advance(GitHubAuthToken.lookupLifetime + 1)
        await token.invalidate("token")
        #expect(await token.value() == "token")
        #expect(lookups.count == 2)
        await token.invalidate("token")
        _ = await token.value()
        #expect(lookups.count == 2)
    }

    @Test func aDeclaredSizePastTheCapStopsTheDownload() async throws {
        let (fetcher, directory) = Self.fetcher(imageByteLimit: 1000)
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .ok(Data(count: 5000), mimeType: "image/png", declaresLength: true, finishes: false) }

        await #expect(throws: RemoteMediaTooLarge.self) {
            try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        }
        #expect(await StubURLProtocol.waitForStop())
    }

    @Test func streamedBytesPastTheCapStopTheDownload() async throws {
        let (fetcher, directory) = Self.fetcher(imageByteLimit: 1000)
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .ok(Data(count: 5000), mimeType: "image/png", declaresLength: false, finishes: false) }

        await #expect(throws: RemoteMediaTooLarge.self) {
            try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes)
        }
        #expect(await StubURLProtocol.waitForStop())
    }

    @Test func aLargeVideoWaitsForAClick() async throws {
        let (fetcher, directory) = Self.fetcher()
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .ok(Data(count: 10), mimeType: "video/mp4", declaredLength: 60 << 20) }

        let media = MarkdownMedia(source: Self.attachment.absoluteString, kind: .video)
        let entry = await RemoteMediaStore.resolve(media, fetcher: fetcher, allowsLocalFiles: false).entry
        guard case let .largeVideo(bytes) = entry else {
            Issue.record("expected a large video, got \(entry)")
            return
        }
        #expect(bytes == 60 << 20)
    }

    @Test func aCancelledFetchFinishes() async throws {
        let (fetcher, directory) = Self.fetcher()
        defer { try? FileManager.default.removeItem(at: directory) }
        StubURLProtocol.reset { _ in .hang }

        let task = Task { try await fetcher.fetch(Self.attachment, videoByteLimit: RemoteMediaLimits.automaticVideoBytes) }
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }

        let second = URL(string: "https://github.com/user-attachments/assets/second")!
        let running = Task { try await fetcher.fetch(second, videoByteLimit: RemoteMediaLimits.automaticVideoBytes) }
        while !StubURLProtocol.requests.contains(where: { $0.url == second }) { try await Task.sleep(for: .milliseconds(10)) }
        running.cancel()
        await #expect(throws: (any Error).self) { try await running.value }
    }

    @Test func downloadsLeaveNoStateBehindHoweverTheyEnd() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let downloader = MediaDownloader(configuration: configuration)
        StubURLProtocol.reset { _ in .ok(Self.png, mimeType: "image/png") }
        let request = URLRequest(url: Self.attachment)

        let early = Task { try await downloader.download(request, caps: RemoteMediaLimits.Caps()) }
        early.cancel()
        await #expect(throws: (any Error).self) { try await early.value }

        for _ in 0..<10 {
            let finished = Task { try await downloader.download(request, caps: RemoteMediaLimits.Caps()) }
            let (file, _) = try await finished.value
            finished.cancel()
            try? FileManager.default.removeItem(at: file)
        }
        #expect(downloader.liveTransfers == 0)
    }
}

nonisolated final class StubTokens: GitHubTokenProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String]
    private var forgotten: [String] = []

    init(_ tokens: [String]) { self.tokens = tokens }

    var invalidated: [String] { lock.withLock { forgotten } }

    func value() async -> String? { lock.withLock { tokens.first } }

    func invalidate(_ token: String) async {
        lock.withLock {
            forgotten.append(token)
            if tokens.first == token { tokens.removeFirst() }
        }
    }
}

nonisolated final class TokenLookups: @unchecked Sendable {
    private let lock = NSLock()
    private let answer: String?
    private var lookups = 0
    private var clock = Date(timeIntervalSinceReferenceDate: 0)

    init(answer: String?) { self.answer = answer }

    var count: Int { lock.withLock { lookups } }
    var now: Date { lock.withLock { clock } }

    func advance(_ seconds: TimeInterval) { lock.withLock { clock += seconds } }

    func run() -> String? {
        lock.withLock {
            lookups += 1
            return answer
        }
    }
}

nonisolated final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Reply {
        /// `finishes` false holds the load open after the body, so only the
        /// session stopping it ends it.
        case ok(Data, mimeType: String, declaresLength: Bool = true, declaredLength: Int? = nil, finishes: Bool = true)
        case status(Int)
        case redirect(to: URL)
        case hang

        static func ok(_ data: Data, mimeType: String, declaredLength: Int) -> Reply {
            .ok(data, mimeType: mimeType, declaresLength: true, declaredLength: declaredLength)
        }
    }

    struct Seen: Sendable {
        let url: URL?
        let authorization: String?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (URLRequest) -> Reply = { _ in .status(500) }
    nonisolated(unsafe) private static var seen: [Seen] = []
    nonisolated(unsafe) private static var stopped = false

    static func reset(_ handler: @escaping (URLRequest) -> Reply) {
        lock.withLock {
            self.handler = handler
            seen = []
            stopped = false
        }
    }

    static var requests: [Seen] { lock.withLock { seen } }
    /// Whether the session stopped a load before this stub finished it.
    static var stoppedEarly: Bool { lock.withLock { stopped } }

    /// Whether the session stops a load within a generous timeout, since
    /// `stopLoading` can arrive after the fetch has already thrown.
    static func waitForStop() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !stoppedEarly, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return stoppedEarly
    }

    private var finished = false
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.seen.append(Seen(url: request.url, authorization: request.authorization))
            return Self.handler(request)
        }
        let url = request.url!
        switch reply {
        case let .ok(data, mimeType, declaresLength, declaredLength, finishes):
            var headers = ["Content-Type": mimeType]
            if declaresLength { headers["Content-Length"] = String(declaredLength ?? data.count) }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            // Paced, so a cancel at the cap lands before the body ends.
            DispatchQueue.global().async { [self] in
                var offset = 0
                while offset < data.count {
                    if Self.lock.withLock({ cancelled }) { return }
                    let end = min(offset + 600, data.count)
                    client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
                    offset = end
                    usleep(20_000)
                }
                if finishes { finish() }
            }
        case let .status(code):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            finish()
        case let .redirect(target):
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            var next = URLRequest(url: target)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            finish()
        case .hang:
            break
        }
    }

    private func finish() {
        Self.lock.withLock { finished = true }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.withLock {
            cancelled = true
            if !finished { Self.stopped = true }
        }
    }
}

private extension URLRequest {
    nonisolated var authorization: String? { value(forHTTPHeaderField: "Authorization") }
}
