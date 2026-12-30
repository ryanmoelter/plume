import Darwin
import Foundation
import os
import Testing

@testable import Plume

/// `CLIServer` answers `CLISocket.send` over a real socket, keeps the socket
/// private, refuses other users, and binds a path only while holding its lock.
///
/// The server answers on the main queue, which the rest of the suite can hold
/// for seconds, so a client waiting on it sets no deadline of its own; the
/// time limit catches a server that never answers.
@MainActor
@Suite(.hangGuard)
struct CLIServerTests {
    /// A socket in its own directory, which the server makes private.
    /// Starts `server` on a path a stopped server just released. A child that
    /// another test forks shares the lock until it execs, so a start can be
    /// refused briefly. Returns false, having recorded an issue, if the lock
    /// never frees.
    private func restart(_ server: CLIServer, at path: String) async throws -> Bool {
        for attempt in 1... {
            do {
                try server.start(path: path)
                return true
            } catch CLIServer.ServerError.alreadyServing where attempt < 1000 && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            } catch CLIServer.ServerError.alreadyServing {
                Issue.record("The lock stayed held after the server stopped, through \(attempt) attempts")
                return false
            }
        }
        return false
    }

    private func temporarySocketPath() -> String {
        "/tmp/plume-cli-test-\(UUID().uuidString.prefix(8))/cli.sock"
    }

    private func removeDirectory(of path: String) {
        try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
    }

    /// The server answers on the main queue, so the blocking client runs off it.
    private func send(_ request: CLIRequest, to path: String) async throws -> CLIResponse {
        try await Task.detached { try CLISocket.send(request, to: path, timeout: nil, replyTimeout: nil) }.value
    }

    private func bindWithoutListening(at path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try #require(CLISocket.makeAddress(path))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        return fd
    }

    private struct ToolRun {
        var connected = false
        var line: Data?
        var exitStatus: Int32 = 0
        var standardError = ""
    }

    /// Runs `process` and takes the line it sends to `listener`, then closes the
    /// connection without a reply, which ends the tool.
    nonisolated private static func run(_ process: Process, listeningOn listener: Int32) throws -> ToolRun {
        let standardError = Pipe()
        process.standardError = standardError
        try process.run()

        var run = ToolRun()
        var hasExited = false
        while !run.connected, !hasExited {
            // Read before polling, so a connection made just before the exit still counts.
            hasExited = !process.isRunning
            var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 50) > 0 else { continue }
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            defer { close(connection) }
            run.connected = true
            run.line = try CLISocket.readLine(from: connection)
        }

        run.standardError = String(decoding: standardError.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        run.exitStatus = process.terminationStatus
        return run
    }

    /// Runs the tool the app embeds, as an agent's shell does. The tool gives up
    /// on a reply after 30 seconds, and `CLIServer` can wait longer than that for
    /// the main queue, so a listener on its own queue takes the request.
    @Test func theToolSendsItsTabsSecret() async throws {
        let tool = try #require(CommandLineHelper.bundledURL)
        let path = temporarySocketPath()
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        defer { removeDirectory(of: path) }
        let listener = try bindWithoutListening(at: path)
        defer { close(listener) }
        try #require(listen(listener, 1) == 0)

        let tabID = UUID()
        let run = try await withCheckedThrowingContinuation { (done: CheckedContinuation<ToolRun, Error>) in
            DispatchQueue(label: "CLIServerTests.tool").async {
                let process = Process()
                process.executableURL = tool
                process.arguments = ["agent", "message", "Ben", "Hi"]
                process.environment = [
                    CLISocket.pathEnvironmentKey: path, CLISocket.tabIDEnvironmentKey: tabID.uuidString,
                    CLISocket.tabSecretEnvironmentKey: "the secret"
                ]
                done.resume(with: Result { try Self.run(process, listeningOn: listener) })
            }
        }

        let line = try #require(
            run.line,
            "The tool \(run.connected ? "connected but sent no request" : "never connected"). It exited with status \(run.exitStatus) and printed: \(run.standardError)"
        )
        let request = try CLILineCodec.decode(CLIRequest.self, from: line)
        #expect(request == .messageAgent(.init(tabID: tabID, to: "Ben", text: "Hi", quiet: false, secret: "the secret")))
    }

    /// JSON has no NaN, so a response holding one can't be encoded.
    @Test func aResponseThatCannotBeEncodedStillAnswers() async throws {
        let server = CLIServer(handler: { _ in
            var quota = QuotaReport(available: true, isUsingOverage: false)
            quota.heardAt = Date(timeIntervalSinceReferenceDate: .nan)
            var response = CLIResponse.success
            response.quota = quota
            return response
        })
        let path = temporarySocketPath()
        try server.start(path: path)
        defer {
            server.stop()
            removeDirectory(of: path)
        }

        let response = try await send(.quota, to: path)

        #expect(!response.ok)
        #expect(response.error != nil)
    }

    @Test func dispatchesARequestToTheHandler() async throws {
        var received: [CLIRequest] = []
        let tabID = UUID()
        let server = CLIServer(handler: { request in
            received.append(request)
            var response = CLIResponse.success
            response.tabID = tabID
            return response
        })
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        var mode = stat()
        #expect(stat(path, &mode) == 0)
        #expect(mode.st_mode & 0o777 == 0o600)

        let request = CLIRequest.newTab(.init(taskID: UUID(), directory: "/tmp", select: true))
        let response = try await send(request, to: path)
        #expect(response.ok)
        #expect(response.tabID == tabID)
        #expect(received == [request])
    }

    /// A handler that suspends answers later, and a request sent behind it
    /// on the same connection still gets its reply second.
    @Test func repliesKeepRequestOrderAcrossASuspendingHandler() async throws {
        let first = UUID()
        let second = UUID()
        let server = CLIServer(handler: { request in
            guard case .newTab(let params) = request else { return .failure("unexpected") }
            if params.taskID == first {
                for _ in 0..<20 { await Task.yield() }
            }
            var response = CLIResponse.success
            response.taskID = params.taskID
            return response
        })
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let lines = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            var data = try CLILineCodec.encode(CLIRequest.newTab(.init(taskID: first, select: false)))
            data.append(try CLILineCodec.encode(CLIRequest.newTab(.init(taskID: second, select: false))))
            try CLISocket.writeAll(data, to: fd)
            // `readLine` drops whatever follows the first line in its read.
            var buffer = CLILineCodec.Buffer()
            var lines: [Data] = []
            var chunk = [UInt8](repeating: 0, count: 4096)
            while lines.count < 2 {
                let count = read(fd, &chunk, chunk.count)
                guard count > 0 else { break }
                buffer.append(Data(chunk[0..<count]))
                while let line = buffer.nextLine() { lines.append(line) }
            }
            return lines
        }.value
        let responses = try lines.map { try CLILineCodec.decode(CLIResponse.self, from: $0) }
        #expect(responses.map(\.taskID) == [first, second])
    }

    @Test func theSocketsDirectoryIsMadePrivate() throws {
        let path = temporarySocketPath()
        let directory = (path as NSString).deletingLastPathComponent
        defer { removeDirectory(of: path) }
        #expect(mkdir(directory, 0o755) == 0)

        let server = CLIServer(handler: { _ in .success })
        try server.start(path: path)
        defer { server.stop() }

        var info = stat()
        #expect(lstat(directory, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }

    @Test func aMalformedLineGetsAnErrorReply() async throws {
        let server = CLIServer(handler: { _ in .success })
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let reply = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            try CLISocket.writeAll(Data("{\"command\":\"launch\"}\n".utf8), to: fd)
            return try CLISocket.readLine(from: fd)
        }.value
        let response = try CLILineCodec.decode(CLIResponse.self, from: try #require(reply))
        #expect(!response.ok)
        #expect(response.error?.contains("unknown command launch") == true)
    }

    @Test func aFinalRequestWithoutANewlineIsAnswered() async throws {
        let server = CLIServer(handler: { _ in .success })
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let reply = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            try CLISocket.writeAll(Data("{\"command\":\"ping\"}".utf8), to: fd)
            shutdown(fd, SHUT_WR)
            return try CLISocket.readLine(from: fd)
        }.value
        let response = try CLILineCodec.decode(CLIResponse.self, from: try #require(reply))
        #expect(response.ok)
    }

    @Test func anOversizedLineGetsAnErrorAndTheConnectionCloses() async throws {
        var handled = false
        var limits = CLIServer.Limits()
        limits.maxBufferedBytes = 64
        let server = CLIServer(handler: { _ in handled = true; return .success }, limits: limits)
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let (reply, afterReply) = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            try CLISocket.writeAll(Data(repeating: UInt8(ascii: "x"), count: 200), to: fd)
            return (try CLISocket.readLine(from: fd), try CLISocket.readLine(from: fd))
        }.value
        let response = try CLILineCodec.decode(CLIResponse.self, from: try #require(reply))
        #expect(response.error == "request exceeds 64 bytes")
        #expect(afterReply == nil)
        #expect(!handled)
    }

    /// The first request is still being answered when the next four arrive;
    /// two fit the queue, and the third gets the error.
    @Test func requestsPastTheQueueLimitGetAnErrorAndTheConnectionCloses() async throws {
        var handled = 0
        let firstStarted = OSAllocatedUnfairLock(initialState: false)
        let restWritten = OSAllocatedUnfairLock(initialState: false)
        var limits = CLIServer.Limits()
        limits.maxQueuedRequests = 2
        let server = CLIServer(handler: { _ in
            handled += 1
            if handled == 1 {
                firstStarted.withLock { $0 = true }
                while !restWritten.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return .success
        }, limits: limits)
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let replies = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            let ping = try CLILineCodec.encode(CLIRequest.ping)
            try CLISocket.writeAll(ping, to: fd)
            while !firstStarted.withLock({ $0 }) { usleep(5_000) }
            try CLISocket.writeAll(ping + ping + ping + ping, to: fd)
            restWritten.withLock { $0 = true }
            var buffer = CLILineCodec.Buffer()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(fd, &chunk, chunk.count)
                guard count > 0 else { break }
                buffer.append(Data(chunk[0..<count]))
            }
            var replies: [Data] = []
            while let line = buffer.nextLine() { replies.append(line) }
            return replies
        }.value
        let responses = try replies.map { try CLILineCodec.decode(CLIResponse.self, from: $0) }
        #expect(responses.map(\.ok) == [true, true, true, false])
        #expect(responses.last?.error == "too many requests queued")
        #expect(handled == 3)
    }

    /// The client's read returns at end-of-file, which only the server's
    /// idle close produces.
    @Test func anIdleConnectionIsClosed() async throws {
        var limits = CLIServer.Limits()
        limits.idleTimeout = 0.1
        let server = CLIServer(handler: { _ in .success }, limits: limits)
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let line = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            return try CLISocket.readLine(from: fd)
        }.value
        #expect(line == nil)
    }

    @Test func aRequestSlowerThanTheIdleTimeoutIsStillAnswered() async throws {
        var limits = CLIServer.Limits()
        limits.idleTimeout = 0.1
        let server = CLIServer(handler: { _ in
            try? await Task.sleep(for: .milliseconds(500))
            return .success
        }, limits: limits)
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        #expect(try await send(.ping, to: path).ok)
    }

    @Test func aPeerFromAnotherUserIsRefused() async throws {
        var handled = false
        let server = CLIServer(handler: { _ in handled = true; return .success }, allowedUID: getuid() + 1)
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let response = try await send(.ping, to: path)
        #expect(!response.ok)
        #expect(response.error == "permission denied")
        #expect(!handled)
    }

    /// The refusal arrives before the peer writes, and the server keeps the
    /// connection open until the peer closes, so the peer's write still lands.
    @Test func aRefusedPeerCanWriteAfterReadingTheRefusal() async throws {
        let server = CLIServer(handler: { _ in .success }, allowedUID: getuid() + 1)
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        defer { server.stop() }

        let (reply, wrote, afterReply) = try await Task.detached {
            let fd = try CLISocket.connect(to: path, timeout: nil)
            defer { close(fd) }
            let reply = try CLISocket.readLine(from: fd)
            let wrote = (try? CLISocket.writeAll(CLILineCodec.encode(CLIRequest.ping), to: fd)) != nil
            return (reply, wrote, try CLISocket.readLine(from: fd))
        }.value
        let response = try CLILineCodec.decode(CLIResponse.self, from: try #require(reply))
        #expect(response.error == "permission denied")
        #expect(wrote)
        #expect(afterReply == nil)
    }

    @Test func aSecondServerOnTheSamePathRefusesAndLeavesTheFirstServing() async throws {
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        let first = CLIServer(handler: { _ in .success })
        try first.start(path: path)
        defer { first.stop() }

        let second = CLIServer(handler: { _ in .success })
        #expect(throws: CLIServer.ServerError.self) { try second.start(path: path) }
        #expect(second.socketPath == nil)
        #expect(try await send(.ping, to: path).ok)

        first.stop()
        guard try await restart(second, at: path) else { return }
        defer { second.stop() }
        #expect(try await send(.ping, to: path).ok)
    }

    @Test func aLeftoverSocketWithNoLockHolderIsReplaced() async throws {
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        #expect(mkdir((path as NSString).deletingLastPathComponent, 0o700) == 0)
        close(try bindWithoutListening(at: path))

        let server = CLIServer(handler: { _ in .success })
        try server.start(path: path)
        defer { server.stop() }
        #expect(try await send(.ping, to: path).ok)
    }

    @Test func stopUnlinksOnlyItsOwnSocket() async throws {
        let server = CLIServer(handler: { _ in .success })
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        try server.start(path: path)
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))

        guard try await restart(server, at: path) else { return }
        unlink(path)
        let replacement = try bindWithoutListening(at: path)
        defer { close(replacement) }
        server.stop()
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func aMissingServerIsUnreachable() {
        #expect(throws: CLISocket.ClientError.self) {
            try CLISocket.send(.ping, to: temporarySocketPath())
        }
    }

    /// What a sandbox does, though it answers EPERM rather than EACCES.
    @Test func aBlockedConnectIsNotAnAbsentApp() throws {
        let path = temporarySocketPath()
        let directory = (path as NSString).deletingLastPathComponent
        #expect(mkdir(directory, 0o700) == 0)
        let listener = try bindWithoutListening(at: path)
        #expect(listen(listener, 1) == 0)
        #expect(chmod(directory, 0) == 0)
        defer {
            chmod(directory, 0o700)
            close(listener)
            removeDirectory(of: path)
        }

        let error = #expect(throws: CLISocket.ClientError.self) { try CLISocket.send(.ping, to: path) }
        #expect(error == .notPermitted("Permission denied"))
        let message = try #require(error.flatMap(CLISocket.blockedMessage(for:)))
        #expect(message.contains("blocked the connection to Plume"))
        #expect(message.contains("outside the sandbox"))
        #expect(!message.contains("isn't running"))

        let console = BufferConsole()
        #expect(!SocketPlumeAppClient(socketPath: path, console: console).openSettings(section: nil))
        #expect(console.stderr.contains("outside the sandbox"))
    }

    @Test(arguments: [(EPERM, true), (EACCES, true), (ENOENT, false), (ECONNREFUSED, false)])
    func onlyAPermissionErrorCountsAsBlocked(code: Int32, isBlocked: Bool) {
        #expect(CLISocket.isPermissionFailure(code) == isBlocked)
        #expect(CLISocket.blockedMessage(for: CLISocket.ClientError.unreachable("gone")) == nil)
    }

    @Test func aRefusedConnectIsRetriedWhileTheSocketFileExists() async throws {
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        #expect(mkdir((path as NSString).deletingLastPathComponent, 0o700) == 0)
        let listener = try bindWithoutListening(at: path)
        defer { close(listener) }

        let connected = try await Task.detached {
            var retry = CLISocket.Retry()
            retry.pause = { _ in listen(listener, 1) }
            let fd = try CLISocket.connect(to: path, retry: retry)
            close(fd)
            return true
        }.value
        #expect(connected)

        let stale = temporarySocketPath()
        defer { removeDirectory(of: stale) }
        #expect(mkdir((stale as NSString).deletingLastPathComponent, 0o700) == 0)
        close(try bindWithoutListening(at: stale))
        #expect(throws: CLISocket.ClientError.self) {
            var retry = CLISocket.Retry()
            retry.attempts = 2
            retry.pause = { _ in }
            _ = try CLISocket.connect(to: stale, retry: retry)
        }
    }

    @Test func aReplyThatTimesOutIsReadOnce() throws {
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        #expect(mkdir((path as NSString).deletingLastPathComponent, 0o700) == 0)
        let listener = try bindWithoutListening(at: path)
        defer { close(listener) }
        #expect(listen(listener, 1) == 0)

        var reads = 0
        let error = #expect(throws: CLISocket.ClientError.self) {
            try CLISocket.send(.ping, to: path, replyTimeout: 0.1) { fd in
                reads += 1
                return try CLISocket.readLine(from: fd)
            }
        }
        #expect(reads == 1)
        guard case .noReply = error else {
            Issue.record("expected noReply, got \(String(describing: error))")
            return
        }
    }

    /// A reply slower than the connect deadline still arrives within its own.
    @Test func theReplyWaitsLongerThanTheConnect() async throws {
        let path = temporarySocketPath()
        defer { removeDirectory(of: path) }
        #expect(mkdir((path as NSString).deletingLastPathComponent, 0o700) == 0)
        let listener = try bindWithoutListening(at: path)
        defer { close(listener) }
        #expect(listen(listener, 1) == 0)

        let server = Task.detached {
            let fd = accept(listener, nil, nil)
            defer { close(fd) }
            _ = try CLISocket.readLine(from: fd)
            usleep(300_000)
            try CLISocket.writeAll(CLILineCodec.encode(CLIResponse.success), to: fd)
        }
        let response = try await Task.detached {
            try CLISocket.send(.ping, to: path, timeout: 0.1, replyTimeout: 10)
        }.value
        try await server.value
        #expect(response.ok)
    }

    @Test func anAcceptedSocketClosesOnExec() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { fds.forEach { close($0) } }

        CLIServer.prepareAcceptedSocket(fds[0])

        #expect(fcntl(fds[0], F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(fds[0], F_GETFL) & O_NONBLOCK != 0)
    }
}
