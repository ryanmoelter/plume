import Foundation
import Synchronization
import Testing

@testable import Plume

/// A child can be reaped before its last line is read. `onExit` still has to
/// come after every line, so a caller that tears down from `onExit` loses
/// nothing, and a grandchild holding a pipe open delays it only for the drain
/// grace. The grace fires only when a test advances its scheduler, and a
/// grandchild that writes late waits for a release file the test creates.
@Suite(.hangGuard)
struct AgentProcessOutputTests {
    @Test func theLastLineArrivesBeforeOnExitThoughOnExitTerminates() async throws {
        let script = "echo first; (sleep 0.2; echo final) & exit 0"
        for _ in 0..<2 {
            let lines = Mutex<[String]>([])
            let (exits, exited) = AsyncStream.makeStream(of: [String].self)
            let box = Mutex<AgentProcess?>(nil)
            let process = AgentProcess(
                label: "output drain test",
                scheduler: ManualTimeoutScheduler(),
                onLine: { line in lines.withLock { $0.append(line) } },
                onExit: { _, _ in
                    let seen = lines.withLock { $0 }
                    let process = box.withLock { box in
                        defer { box = nil }
                        return box
                    }
                    DispatchQueue.global().async {
                        process?.terminate()
                        exited.yield(seen)
                    }
                }
            )
            box.withLock { $0 = process }
            try process.start(arguments: ["/bin/sh", "-c", script], workingDirectory: nil, environment: [:])
            var linesAtExit: [String] = []
            for await seen in exits {
                linesAtExit = seen
                break
            }
            #expect(linesAtExit.last == "final")
        }
    }

    @Test func noLineArrivesAfterOnExitWhenAGrandchildHoldsStdout() async throws {
        let gate = Gate()
        defer { gate.remove() }
        let scheduler = ManualTimeoutScheduler()
        let lines = Mutex<[String]>([])
        let linesAtExit = Mutex<[String]?>(nil)
        let (exits, exited) = AsyncStream.makeStream(of: Void.self)
        let process = AgentProcess(
            label: "late grandchild test",
            scheduler: scheduler,
            onLine: { line in lines.withLock { $0.append(line) } },
            onExit: { _, _ in
                linesAtExit.withLock { $0 = lines.withLock { $0 } }
                exited.yield()
            }
        )
        try process.start(
            arguments: ["/bin/sh", "-c", "echo first; (\(gate.wait); echo late; touch '\(gate.done)') & exit 0"],
            workingDirectory: nil, environment: [:])

        await scheduler.waitUntilScheduled()
        #expect(linesAtExit.withLock { $0 } == nil)
        // The grace exists to let this line arrive; firing it first would drop it.
        while lines.withLock({ $0 }).isEmpty, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        scheduler.advance(by: .seconds(1))
        for await _ in exits { break }
        #expect(linesAtExit.withLock { $0 } == ["first"])

        gate.open()
        await gate.waitUntilDone()
        #expect(lines.withLock { $0 } == ["first"])
    }

    /// The child exits 3 while a grandchild keeps stdout open, so the exit is
    /// still held when the caller terminates.
    @Test func anExitTheChildReachedSurvivesATerminateDuringTheDrain() async throws {
        let gate = Gate()
        defer { gate.open(); gate.remove() }
        let scheduler = ManualTimeoutScheduler()
        let exits = Mutex<[Int32]>([])
        let (exitStream, exited) = AsyncStream.makeStream(of: Void.self)
        let firstLine = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let process = AgentProcess(
            label: "terminate during drain test",
            scheduler: scheduler,
            onLine: { _ in firstLine.withLock { $0?.resume(); $0 = nil } },
            onExit: { status, _ in
                exits.withLock { $0.append(status) }
                exited.yield()
            }
        )
        await withCheckedContinuation { continuation in
            firstLine.withLock { $0 = continuation }
            do {
                try process.start(
                    arguments: ["/bin/sh", "-c", "echo first; (\(gate.wait); echo late) & exit 3"],
                    workingDirectory: nil, environment: [:])
            } catch {
                firstLine.withLock { $0?.resume(); $0 = nil }
            }
        }
        await process.waitUntilExited()
        #expect(process.processIdentifier == nil)
        process.terminate()
        await scheduler.waitUntilScheduled()
        scheduler.advance(by: .seconds(1))
        for await _ in exitStream { break }
        process.terminate()
        #expect(exits.withLock { $0 } == [3])
    }

    /// Stdout closes at once while a grandchild writes stderr after the exit,
    /// the order a `command not found` launch can arrive in.
    @Test func aFailedLaunchReportsStderrThatArrivesAfterTheExit() async throws {
        let (exits, exited) = AsyncStream.makeStream(of: (Int32, String?).self)
        let process = AgentProcess(
            label: "late stderr test",
            scheduler: ManualTimeoutScheduler(),
            onLine: { _ in },
            onExit: { status, reason in exited.yield((status, reason)) }
        )
        try process.start(
            arguments: ["/bin/sh", "-c", "(exec 1>&-; sleep 0.3; echo 'claude: command not found' >&2) & exit 127"],
            workingDirectory: nil, environment: [:])
        var exit: (Int32, String?) = (-1, nil)
        for await reported in exits {
            exit = reported
            break
        }
        withExtendedLifetime(process) {}
        #expect(exit.0 == 127)
        // The login shell's own startup can warn on stderr first.
        #expect(exit.1?.split(separator: "\n").last == "claude: command not found")
    }

    /// Holds a grandchild until the test opens it, then records that it ran.
    private struct Gate {
        private let directory = FileManager.default.temporaryDirectory.appending(path: "plume-gate-\(UUID().uuidString)")
        var release: String { directory.appending(path: "release").path }
        var done: String { directory.appending(path: "done").path }
        /// A shell loop that returns once the gate opens, or its directory is gone.
        var wait: String { "while [ ! -e '\(release)' ] && [ -d '\(directory.path)' ]; do sleep 0.05; done" }

        init() {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        func open() {
            FileManager.default.createFile(atPath: release, contents: nil)
        }

        func waitUntilDone() async {
            while !FileManager.default.fileExists(atPath: done), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
