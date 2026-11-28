import Darwin
import Foundation

/// The real simctl behind `plume devices --kind=simulator`. Plume boots and shuts down existing
/// devices only; it never creates or deletes one. It keeps no state, so a long-running app sees
/// an Xcode selected after launch.
nonisolated final class LiveSimulatorEnvironment: SimulatorEnvironment, Sendable {
    /// An absolute path, since a GUI-launched app doesn't inherit the shell's PATH.
    static let xcrun = "/usr/bin/xcrun"
    static let listTimeout: Duration = .seconds(30)
    /// For a list read while holding the registry lock, which every other command waits on.
    static let lockedListTimeout: Duration = .seconds(10)
    static let shutdownTimeout: Duration = .seconds(60)
    /// A first boot after an Xcode update can migrate data for minutes.
    static let bootTimeout: Duration = .seconds(600)

    func now() -> Date { Date() }

    var processID: Int32 { getpid() }

    func isProcessAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno != ESRCH
    }

    /// `xcode-select -p`, which never prompts. `xcrun` with only the command line tools installed,
    /// or none, offers to install them in a dialog, so nothing runs it without an Xcode selected.
    private static func developerDirectory() -> String? {
        guard let result = try? ChildProcess.run(executable: "/usr/bin/xcode-select", arguments: ["-p"], timeout: .seconds(10)),
              result.status == 0
        else { return nil }
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    func isAvailable() -> Bool {
        guard let developerDirectory = Self.developerDirectory() else { return false }
        return FileManager.default.isExecutableFile(atPath: "\(developerDirectory)/usr/bin/simctl")
    }

    private func simctl(_ arguments: [String], timeout: Duration) throws -> ChildProcessResult {
        guard isAvailable() else {
            throw CLIFailure("simctl not found; install Xcode and select it with `xcode-select -s`")
        }
        let result: ChildProcessResult
        do {
            result = try ChildProcess.run(executable: Self.xcrun, arguments: ["simctl"] + arguments, timeout: timeout)
        } catch {
            throw CLIFailure("couldn't run `xcrun simctl`: \(error.localizedDescription)")
        }
        if result.timedOut {
            throw CLIFailure("`simctl \(arguments.joined(separator: " "))` timed out")
        }
        return result
    }

    private static func failure(_ arguments: [String], _ result: ChildProcessResult) -> CLIFailure {
        let reason = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        // xcrun's own words when no Xcode is selected, rather than simctl's.
        let hint = reason.contains("xcrun: error") ? "; select an Xcode with `xcode-select -s`" : ""
        return CLIFailure("`simctl \(arguments.joined(separator: " "))` failed: \(reason.isEmpty ? "exit \(result.status)" : reason)\(hint)")
    }

    func simulators(timeout: Duration) throws -> [Simulator] {
        let arguments = ["list", "devices", "available", "--json"]
        let result = try simctl(arguments, timeout: timeout)
        guard result.status == 0 else { throw Self.failure(arguments, result) }
        return try SimctlDeviceList.parse(Data(result.stdout.utf8))
    }

    func boot(udid: String, log: (String) -> Void) throws {
        log("booting simulator \(udid)…")
        // `-b` boots a shut-down device, then waits; a device already booting or booted is only
        // waited on. `simctl boot` refuses one mid-boot.
        let arguments = ["bootstatus", udid, "-b"]
        let status = try simctl(arguments, timeout: Self.bootTimeout)
        guard status.status == 0 else { throw Self.failure(arguments, status) }
        log("\(udid) booted")
    }

    func shutdown(udid: String) throws {
        let result = try simctl(["shutdown", udid], timeout: Self.shutdownTimeout)
        if result.status != 0, !result.stderr.contains("current state: Shutdown") {
            throw Self.failure(["shutdown", udid], result)
        }
    }
}
