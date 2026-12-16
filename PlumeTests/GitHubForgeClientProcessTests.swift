import Testing
import Foundation
@testable import Plume

/// The subprocess plumbing, exercised against harmless commands rather than
/// `gh` — these must pass with no network and no GitHub auth.
@Suite(.hangGuard)
struct GitHubForgeClientProcessTests {
    /// The shape `GHCommand.run` launches.
    private func launch(_ command: String) -> (process: Process, stdout: Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-mc", LoginShellCommand.wrap("exec " + command)]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        return (process, output)
    }

    private func read(_ pipe: Pipe) -> String {
        String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A login shell is the only thing that finds a Homebrew binary from a
    /// GUI-launched app, so the wrap has to survive into a real PATH lookup.
    @Test func theLoginShellResolvesABinaryByPath() throws {
        let (process, output) = launch("command -v git")
        try process.run()
        let stdout = read(output)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(stdout.hasSuffix("git"))
    }

    /// `-m` puts the command in a process group led by the child, which is
    /// what `kill(-pid)` needs.
    @Test func theCommandLeadsItsOwnProcessGroup() throws {
        let (process, output) = launch("echo $$")
        try process.run()
        let stdout = read(output)
        process.waitUntilExit()
        #expect(Int32(stdout) == process.processIdentifier)
    }

    /// Killing only the process leaves `gh` holding the pipe's write end, so
    /// the read blocks for as long as the command would have taken and the
    /// deadline buys nothing. The group kill is what actually bounds it.
    @Test func aHungCommandIsBoundedByItsDeadline() async throws {
        let gate = CommandGate()
        defer { gate.remove() }
        let (process, output) = launch(gate.command)
        let exited = Self.exitStream(of: process)
        try process.run()
        var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        #expect(try await lines.next() == "running")

        #expect(kill(-process.processIdentifier, SIGKILL) == 0)
        try await gate.readToEnd(&lines)
        for await _ in exited { break }
        process.waitUntilExit()

        #expect(!gate.isOpen, "the kill did not reach the command")
        #expect(process.terminationReason == .uncaughtSignal)
    }

    @Test func cancellingTheTaskKillsTheCommand() async throws {
        let gate = CommandGate()
        defer { gate.remove() }
        let task = Task {
            try await GHCommand.run(command: ["/bin/sh", "-c", gate.script], in: NSTemporaryDirectory(), timeout: .seconds(3600))
        }
        await gate.waitUntilRunning()
        task.cancel()

        await withTaskCancellationHandler {
            await #expect(throws: CancellationError.self) { try await task.value }
        } onCancel: {
            gate.open()
        }
        #expect(!gate.isOpen, "the kill did not reach the command")
    }

    @Test func aHungCommandLeavesNoSurvivor() async throws {
        let gate = CommandGate()
        defer { gate.remove() }
        let (process, output) = launch(gate.command)
        let exited = Self.exitStream(of: process)
        try process.run()
        var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        #expect(try await lines.next() == "running")

        kill(-process.processIdentifier, SIGKILL)
        try await gate.readToEnd(&lines)
        for await _ in exited { break }

        #expect(runningProcesses().contains(gate.marker) == false)
    }

    private static func exitStream(of process: Process) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        process.terminationHandler = { _ in continuation.yield() }
        return stream
    }

    private func runningProcesses() -> String {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ax", "-o", "command"]
        let output = Pipe()
        ps.standardOutput = output
        ps.standardError = Pipe()
        try? ps.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test func aTimeoutIsDistinctFromAPlainFailure() {
        #expect(PullRequestFetchState.failing(ForgeError(message: "x", kind: .timedOut)) == .timedOut)
        #expect(PullRequestFetchState.failing(ForgeError(message: "x")) == .failed("x"))
    }

    /// A command that reports it is running, then waits for a release file.
    /// Only the time limit opens the gate, so a command that ends with the
    /// gate shut was ended by the kill.
    private struct CommandGate {
        let marker = "plume-forge-probe-\(UUID().uuidString)"
        private let directory = FileManager.default.temporaryDirectory.appending(path: "plume-forge-gate-\(UUID().uuidString)")
        private var release: String { directory.appending(path: "release").path }
        private var running: String { directory.appending(path: "running").path }

        init() {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        var script: String {
            "echo running; touch '\(running)'; while [ ! -e '\(release)' ] && [ -d '\(directory.path)' ]; do sleep 0.05; done # \(marker)"
        }

        /// `script` in the form `launch` takes, which prepends `exec`.
        var command: String { "/bin/sh -c \(shellQuoted(script))" }

        var isOpen: Bool { FileManager.default.fileExists(atPath: release) }

        func open() {
            FileManager.default.createFile(atPath: release, contents: nil)
        }

        func waitUntilRunning() async {
            await withTaskCancellationHandler {
                while !FileManager.default.fileExists(atPath: running), !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
            } onCancel: {
                open()
            }
        }

        func readToEnd(_ lines: inout AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator) async throws {
            var iterator = lines
            try await withTaskCancellationHandler {
                while try await iterator.next() != nil {}
            } onCancel: {
                open()
            }
            lines = iterator
        }

        func remove() {
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
