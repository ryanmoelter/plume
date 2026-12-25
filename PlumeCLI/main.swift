import Darwin
import Foundation

let environment = ProcessInfo.processInfo.environment
let executableName = CommandLine.arguments.first.map { ($0 as NSString).lastPathComponent } ?? "plume"

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func run(_ invocation: CLIInvocation) -> Int32 {
    switch invocation {
    case .help:
        print(CLICommandLine.usage)
    case .version:
        print("plume \(BundleVersion.current() ?? "(not inside Plume.app)")")
    case .notify(let title, let body):
        Notify.send(title: title, body: body)
    case .presence(let json):
        let report = Presence.current()
        if json {
            guard let line = try? CLILineCodec.encode(report) else { return CLIExitCode.failure }
            FileHandle.standardOutput.write(line)
        } else {
            print(report.state.rawValue)
        }
    case .quota(let json):
        return Quota.run(json: json)
    case .quotaWatch(let thresholds, let quiet):
        return AgentCommands.watchQuota(thresholds: thresholds, quiet: quiet)
    case .quotaUnwatch:
        return AgentCommands.unwatchQuota()
    case .newTab(let directory, let taskID, let select):
        return NewTab.run(directory: directory, taskID: taskID, select: select)
    case .open(let path, let taskID, let select):
        return OpenFile.run(path: path, taskID: taskID, select: select)
    case .issue(let action, let issue, let taskID):
        return IssueLink.run(action, issue: issue, taskID: taskID)
    case .agentList(let json):
        return AgentCommands.list(json: json)
    case .agentMessage(let recipient, let text, let quiet):
        return AgentCommands.message(to: recipient, text: text, quiet: quiet)
    case .shellInit(let aliasNames):
        print(ShellIntegration.zsh(aliasNames: aliasNames), terminator: "")
    case .wt(let arguments):
        return WT.main(arguments, environment: environment, console: StandardConsole(), version: BundleVersion.current())
    case .stack(let arguments):
        return Stack.main(arguments, environment: environment, console: StandardConsole(), version: BundleVersion.current())
    case .devices(let arguments):
        return Devices.main(arguments, environment: environment, console: StandardConsole())
    }
    return CLIExitCode.success
}

enum Notify {
    /// Never fails its caller, which is often a hook: inside a Plume tab the
    /// app routes it, otherwise the terminal gets an OSC 777, and with no
    /// terminal at all it does nothing.
    static func send(title: String, body: String) {
        if let tabID = environment[CLISocket.tabIDEnvironmentKey].flatMap(UUID.init(uuidString:)),
           let path = CLISocket.resolvedPath(environment: environment) {
            let request = CLIRequest.notify(.init(tabID: tabID, title: title, body: body))
            do {
                if try CLISocket.send(request, to: path, timeout: 2, replyTimeout: 30).ok { return }
            } catch {
                if let blocked = CLISocket.blockedMessage(for: error) { printError("plume: \(blocked)") }
            }
        }
        writeToTerminal(CLICommandLine.osc777(title: title, body: body))
    }

    /// The escape has to reach the terminal, not stdout: called inside
    /// `$(...)` or with stdout redirected, stdout would notify nothing. With
    /// no controlling terminal the open fails, and that is the silent case.
    private static func writeToTerminal(_ payload: String) {
        let fd = open("/dev/tty", O_WRONLY | O_NOCTTY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        try? CLISocket.writeAll(Data(payload.utf8), to: fd)
    }
}

enum Quota {
    static func run(json: Bool) -> Int32 {
        guard let path = CLISocket.resolvedPath(environment: environment) else {
            printError("plume: this tab's Plume exported no \(CLISocket.pathEnvironmentKey), so it can't be reached")
            return CLIExitCode.failure
        }
        do {
            let response = try CLISocket.send(.quota, to: path, replyTimeout: 30)
            guard response.ok, let report = response.quota else {
                printError("plume: \(response.error ?? "Plume returned no quota")")
                return CLIExitCode.failure
            }
            if json {
                FileHandle.standardOutput.write(try report.jsonData() + Data([0x0A]))
            } else {
                print(report.text())
            }
            return CLIExitCode.success
        } catch CLISocket.ClientError.unreachable {
            printError("plume: Plume isn't running")
            return CLIExitCode.failure
        } catch {
            printError("plume: \(error.localizedDescription)")
            return CLIExitCode.failure
        }
    }
}

enum NewTab {
    static func run(directory: String?, taskID: String?, select: Bool) -> Int32 {
        var target = CLIRequest.NewTab(select: select)
        if let taskID {
            guard let taskUUID = UUID(uuidString: taskID) else {
                printError("plume: '\(taskID)' is not a task ID")
                return CLIExitCode.usage
            }
            target.taskID = taskUUID
        } else if let tabID = environment[CLISocket.tabIDEnvironmentKey].flatMap(UUID.init(uuidString:)) {
            // The tab rather than the task, since a moved tab keeps its ID
            // but not its task.
            target.tabID = tabID
        } else if let taskUUID = environment[CLISocket.taskIDEnvironmentKey].flatMap(UUID.init(uuidString:)) {
            target.taskID = taskUUID
        } else {
            printError("plume: not inside a Plume task; pass --task ID")
            return CLIExitCode.failure
        }
        if let directory {
            let path = CLIPath.absolute(directory)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                printError("plume: no such directory: \(directory)")
                return CLIExitCode.failure
            }
            target.directory = path
        }

        guard let path = CLISocket.resolvedPath(environment: environment) else {
            printError("plume: this tab's Plume exported no \(CLISocket.pathEnvironmentKey), so it can't be reached")
            return CLIExitCode.failure
        }
        let request = CLIRequest.newTab(target)
        do {
            let response = try CLISocket.send(request, to: path, replyTimeout: 30)
            guard response.ok, let tabID = response.tabID else {
                printError("plume: \(response.error ?? "Plume could not open the tab")")
                return CLIExitCode.failure
            }
            print(tabID.uuidString)
            return CLIExitCode.success
        } catch CLISocket.ClientError.unreachable {
            printError("plume: Plume isn't running")
            return CLIExitCode.failure
        } catch {
            printError("plume: \(error.localizedDescription)")
            return CLIExitCode.failure
        }
    }
}

enum OpenFile {
    /// Prints the tab's ID. An http(s) URL opens in a web tab instead.
    static func run(path: String, taskID: String?, select: Bool) -> Int32 {
        if let url = OpenWeb.webURL(path) { return OpenWeb.run(url: url, taskID: taskID, select: select) }
        let absolute = CLIPath.absolute(path)
        guard FileTabContent(path: absolute) != nil else {
            printError("plume: \(FileTabContent.refusal(of: path))")
            return CLIExitCode.failure
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory), !isDirectory.boolValue else {
            printError("plume: no such file: \(path)")
            return CLIExitCode.failure
        }
        return OpenCaller.send(taskID: taskID, failure: "Plume could not open the file") { taskID, tabID in
            .openMarkdown(CLIRequest.OpenMarkdown(path: absolute, taskID: taskID, tabID: tabID, select: select))
        }
    }
}

enum OpenWeb {
    static func webURL(_ argument: String) -> URL? {
        guard let url = URL(string: argument), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host() != nil else { return nil }
        return url
    }

    /// Opens beside the calling tab. Prints the tab's ID.
    static func run(url: URL, taskID: String?, select: Bool) -> Int32 {
        OpenCaller.send(taskID: taskID, failure: "Plume could not open the page") { taskID, tabID in
            .openWeb(CLIRequest.OpenWeb(url: url.absoluteString, taskID: taskID, tabID: tabID, select: select))
        }
    }
}

/// Names the task the way `tab new` does: `--task`, else the calling tab,
/// else `PLUME_TASK_ID`. Sends the request and prints the tab's ID.
enum OpenCaller {
    static func send(
        taskID: String?, failure: String, request: (_ taskID: UUID?, _ tabID: UUID?) -> CLIRequest
    ) -> Int32 {
        let built: CLIRequest
        if let taskID {
            guard let taskUUID = UUID(uuidString: taskID) else {
                printError("plume: '\(taskID)' is not a task ID")
                return CLIExitCode.usage
            }
            built = request(taskUUID, nil)
        } else if let tabID = environment[CLISocket.tabIDEnvironmentKey].flatMap(UUID.init(uuidString:)) {
            built = request(nil, tabID)
        } else if let taskUUID = environment[CLISocket.taskIDEnvironmentKey].flatMap(UUID.init(uuidString:)) {
            built = request(taskUUID, nil)
        } else {
            printError("plume: not inside a Plume task; pass --task ID")
            return CLIExitCode.failure
        }
        guard let socket = CLISocket.resolvedPath(environment: environment) else {
            printError("plume: this tab's Plume exported no \(CLISocket.pathEnvironmentKey), so it can't be reached")
            return CLIExitCode.failure
        }
        do {
            let response = try CLISocket.send(built, to: socket, replyTimeout: 30)
            guard response.ok, let tabID = response.tabID else {
                printError("plume: \(response.error ?? failure)")
                return CLIExitCode.failure
            }
            print(tabID.uuidString)
            return CLIExitCode.success
        } catch CLISocket.ClientError.unreachable {
            printError("plume: Plume isn't running")
            return CLIExitCode.failure
        } catch {
            printError("plume: \(error.localizedDescription)")
            return CLIExitCode.failure
        }
    }
}

enum IssueLink {
    /// Names the task the way `tab new` does: `--task`, else the calling tab's current task, else
    /// `PLUME_TASK_ID`. Prints the identifier the app linked.
    static func run(_ action: IssueAction, issue: String, taskID: String?) -> Int32 {
        var params = CLIRequest.LinkIssue(issue: issue)
        if let taskID {
            guard let taskUUID = UUID(uuidString: taskID) else {
                printError("plume: '\(taskID)' is not a task ID")
                return CLIExitCode.usage
            }
            params.taskID = taskUUID
        } else if let tabID = environment[CLISocket.tabIDEnvironmentKey].flatMap(UUID.init(uuidString:)) {
            params.tabID = tabID
        } else if let taskUUID = environment[CLISocket.taskIDEnvironmentKey].flatMap(UUID.init(uuidString:)) {
            params.taskID = taskUUID
        } else {
            printError("plume: not inside a Plume task; pass --task ID")
            return CLIExitCode.failure
        }
        guard let path = CLISocket.resolvedPath(environment: environment) else {
            printError("plume: this tab's Plume exported no \(CLISocket.pathEnvironmentKey), so it can't be reached")
            return CLIExitCode.failure
        }
        let request: CLIRequest = action == .link ? .linkIssue(params) : .unlinkIssue(params)
        do {
            let response = try CLISocket.send(request, to: path, replyTimeout: 30)
            guard response.ok, let identifier = response.issue else {
                printError("plume: \(response.error ?? "Plume could not \(action.rawValue) the issue")")
                return CLIExitCode.failure
            }
            print(identifier)
            return CLIExitCode.success
        } catch CLISocket.ClientError.unreachable {
            printError("plume: Plume isn't running")
            return CLIExitCode.failure
        } catch {
            printError("plume: \(error.localizedDescription)")
            return CLIExitCode.failure
        }
    }
}

enum BundleVersion {
    /// Read from the enclosing app's Info.plist, so the tool needs no
    /// version of its own. Follows the `~/.local/bin` symlink to find it.
    static func current() -> String? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let executable = URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        guard
            let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")),
            let version = info["CFBundleShortVersionString"] as? String
        else { return nil }
        if let build = info["CFBundleVersion"] as? String { return "\(version) (\(build))" }
        return version
    }
}

do {
    let invocation = try CLICommandLine.parse(Array(CommandLine.arguments.dropFirst()), executableName: executableName)
    exit(run(invocation))
} catch let error as CLIUsageError {
    if let message = error.message { printError("plume: \(message)") }
    printError(error.usage)
    exit(CLIExitCode.usage)
} catch {
    printError("plume: \(error.localizedDescription)")
    exit(CLIExitCode.failure)
}
