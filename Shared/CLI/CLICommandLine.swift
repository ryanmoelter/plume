import Foundation

/// What a `plume` command line asks for. Parsing lives here rather than in
/// the tool so PlumeTests can reach it.
nonisolated enum CLIInvocation: Equatable, Sendable {
    case help
    case version
    case notify(title: String, body: String)
    case presence(json: Bool)
    case quota(json: Bool)
    /// `thresholds` nil means the defaults.
    case quotaWatch(thresholds: [Int]?, quiet: Bool)
    case quotaUnwatch
    case newTab(directory: String?, taskID: String?, select: Bool)
    /// `path` as typed, resolved against the working directory by the tool.
    case open(path: String, taskID: String?, select: Bool)
    case issue(IssueAction, issue: String, taskID: String?)
    case agentList(json: Bool)
    /// `to` is an agent's name or ID, as typed.
    case agentMessage(to: String, text: String, quiet: Bool)
    /// `aliasNames` are the bare commands to define, in the order asked.
    case shellInit(aliasNames: [String])
    /// `plume wt …`, or any arguments when invoked as `wt`.
    case wt([String])
    /// `plume stack …`, or any arguments when invoked as `stack`.
    case stack([String])
    /// `plume devices …`.
    case devices([String])
}

nonisolated enum IssueAction: String, Equatable, Sendable {
    case link, unlink
}

nonisolated struct CLIUsageError: Error, Equatable, Sendable {
    /// Nil when the usage alone answers, as for `-h`.
    var message: String?
    var usage: String
}

nonisolated enum CLIExitCode {
    static let success: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 2
}

nonisolated enum CLICommandLine {
    /// The legacy name, still linked, which skips straight to `notify`.
    static let notifyAlias = "plume-notify"
    /// The opt-in name for `plume wt`.
    static let wtAlias = "wt"
    /// The opt-in name for `plume stack`.
    static let stackAlias = "stack"

    static let usage = """
        usage: plume <command> [options]

        Commands:
          notify <title> [body]     Send a desktop notification for this tab
          presence [--json]         Print whether the Mac is awake, asleep or locked
          quota [--json]            Print the Claude 5h and 7d quota Plume last heard
          quota watch [--at 70,90] [--quiet]
                                    Alert this agent as its quota runs down, waking
                                    it if it is idle, until the shortest window
                                    resets; --quiet never starts a turn
          quota unwatch             Stop those alerts
          tab new [--cwd DIR] [--task ID] [--select]
                                    Open a terminal tab in this task, print its ID
          open <file|URL> [--task ID] [--select]
                                    Open a markdown, image or video file in a tab, or
                                    a web page in a web tab beside this one, print
                                    its ID
          issue link|unlink <ID|URL> [--task ID]
                                    Link a Linear issue to this task, or unlink it
          agent list [--json]       List the open agents: id, name, status and task
          agent message <name|id> <text> [--quiet]
                                    Message another agent, waking it if it is idle;
                                    --quiet waits for its next turn instead
          wt <command>              Manage worktrees (`plume wt help`)
          stack <command>           Manage stacked branches (`plume stack help`)
          devices <command>         Lease Android devices between agents (`plume devices help`)
          init zsh [--aliases] [--alias NAME]
                                    Print zsh completions, for `eval "$(plume init zsh)"`;
                                    --aliases adds a bare `wt`, whose `wt switch` cds,
                                    and a `stack` alias; --alias adds one of them
          help                      Show this help
          --version                 Print Plume's version
        """

    static let notifyUsage = """
        usage: plume notify <title> [body]
               plume notify --title <title> [--body <body>]
        """

    static let notifyAliasUsage = """
        usage: plume-notify <title> [body]
               plume-notify --title <title> [--body <body>]
        """

    static let tabUsage = "usage: plume tab new [--cwd DIR] [--task ID] [--select]"
    static let openUsage = "usage: plume open <file|URL> [--task ID] [--select]"
    static let issueUsage = "usage: plume issue link|unlink <ID|URL> [--task ID]"
    static let initUsage = "usage: plume init zsh [--aliases] [--alias wt|stack]..."

    /// `arguments` excludes argv[0]; `executableName` is its basename.
    static func parse(_ arguments: [String], executableName: String) throws -> CLIInvocation {
        if executableName == notifyAlias {
            return try parseNotify(arguments, usage: notifyAliasUsage)
        }
        if executableName == wtAlias {
            return .wt(arguments)
        }
        if executableName == stackAlias {
            return .stack(arguments)
        }
        guard let command = arguments.first else { return .help }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "-h", "--help":
            return .help
        case "--version", "version":
            return .version
        case "notify":
            return try parseNotify(rest)
        case "presence":
            return try parsePresence(rest)
        case "quota":
            return try parseQuota(rest)
        case "tab":
            return try parseTab(rest)
        case "open":
            return try parseOpen(rest)
        case "issue":
            return try parseIssue(rest)
        case "agent":
            return try parseAgent(rest)
        case "init":
            return try parseInit(rest)
        case "wt":
            return .wt(rest)
        case "stack":
            return .stack(rest)
        case "devices":
            return .devices(rest)
        default:
            throw CLIUsageError(message: "unknown command '\(command)'", usage: usage)
        }
    }

    /// Arguments apply in order and the last one naming a field wins, so the
    /// first positional sets the title even after `--title`. `--` is skipped
    /// without ending the options, and `-h` is a usage error.
    static func parseNotify(_ arguments: [String], usage notifyUsage: String = notifyUsage) throws -> CLIInvocation {
        var title: String?
        var body: String?
        var positionalCount = 0
        var index = 0

        func value(after flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw CLIUsageError(message: "\(flag) needs a value", usage: notifyUsage)
            }
            index += 1
            return arguments[index]
        }

        func takePositional(_ argument: String) throws {
            positionalCount += 1
            switch positionalCount {
            case 1: title = argument
            case 2: body = argument
            default: throw CLIUsageError(message: "too many arguments", usage: notifyUsage)
            }
        }

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--title": title = try value(after: argument)
            case "--body", "--message": body = try value(after: argument)
            case "-h", "--help": throw CLIUsageError(message: nil, usage: notifyUsage)
            case "--": break
            default: try takePositional(argument)
            }
            index += 1
        }

        guard let title, !title.isEmpty else {
            throw CLIUsageError(message: "a title is required", usage: notifyUsage)
        }
        return .notify(title: title, body: body ?? "")
    }

    static func parsePresence(_ arguments: [String]) throws -> CLIInvocation {
        switch arguments {
        case []: return .presence(json: false)
        case ["--json"]: return .presence(json: true)
        default: throw CLIUsageError(message: "unexpected argument '\(arguments[0])'", usage: "usage: plume presence [--json]")
        }
    }

    static func parseTab(_ arguments: [String]) throws -> CLIInvocation {
        guard arguments.first == "new" else {
            throw CLIUsageError(message: "expected 'tab new'", usage: tabUsage)
        }
        var directory: String?
        var taskID: String?
        var select = false
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--cwd", "--task":
                guard index + 1 < arguments.count else {
                    throw CLIUsageError(message: "\(argument) needs a value", usage: tabUsage)
                }
                index += 1
                if argument == "--cwd" { directory = arguments[index] } else { taskID = arguments[index] }
            case "--select":
                select = true
            default:
                throw CLIUsageError(message: "unexpected argument '\(argument)'", usage: tabUsage)
            }
            index += 1
        }
        return .newTab(directory: directory, taskID: taskID, select: select)
    }

    static func parseOpen(_ arguments: [String]) throws -> CLIInvocation {
        var path: String?
        var taskID: String?
        var select = false
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--task":
                guard let value = rest.popFirst() else {
                    throw CLIUsageError(message: "--task needs a value", usage: openUsage)
                }
                taskID = value
            case "--select":
                select = true
            case "-h", "--help":
                throw CLIUsageError(message: nil, usage: openUsage)
            default:
                guard path == nil, !argument.hasPrefix("-") else {
                    throw CLIUsageError(message: "unexpected argument '\(argument)'", usage: openUsage)
                }
                path = argument
            }
        }
        guard let path else { throw CLIUsageError(message: "a file is required", usage: openUsage) }
        return .open(path: path, taskID: taskID, select: select)
    }

    static func parseIssue(_ arguments: [String]) throws -> CLIInvocation {
        guard let name = arguments.first, let action = IssueAction(rawValue: name) else {
            throw CLIUsageError(message: "expected 'issue link' or 'issue unlink'", usage: issueUsage)
        }
        var issue: String?
        var taskID: String?
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            switch argument {
            case "--task":
                guard let value = rest.popFirst() else {
                    throw CLIUsageError(message: "--task needs a value", usage: issueUsage)
                }
                taskID = value
            case "-h", "--help":
                throw CLIUsageError(message: nil, usage: issueUsage)
            default:
                guard issue == nil, !argument.hasPrefix("-") else {
                    throw CLIUsageError(message: "unexpected argument '\(argument)'", usage: issueUsage)
                }
                issue = argument
            }
        }
        guard let issue, !issue.isEmpty else {
            throw CLIUsageError(message: "an issue identifier or URL is required", usage: issueUsage)
        }
        return .issue(action, issue: issue, taskID: taskID)
    }

    static func parseInit(_ arguments: [String]) throws -> CLIInvocation {
        guard arguments.first == "zsh" else {
            throw CLIUsageError(message: "only zsh is supported", usage: initUsage)
        }
        var names: [String] = []
        func add(_ name: String) {
            if !names.contains(name) { names.append(name) }
        }
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            switch argument {
            case "--aliases":
                ShellIntegration.aliasedSubcommands.forEach(add)
            case "--alias":
                guard let name = rest.popFirst() else {
                    throw CLIUsageError(message: "--alias needs a name", usage: initUsage)
                }
                guard ShellIntegration.aliasedSubcommands.contains(name) else {
                    let valid = ShellIntegration.aliasedSubcommands.joined(separator: ", ")
                    throw CLIUsageError(message: "unknown alias '\(name)'; use one of: \(valid)", usage: initUsage)
                }
                add(name)
            default:
                throw CLIUsageError(message: "unexpected argument '\(argument)'", usage: initUsage)
            }
        }
        return .shellInit(aliasNames: names)
    }

    // MARK: Notify fallback

    /// OSC 777 delimits its fields with semicolons and ends at BEL, so either
    /// inside the text would truncate the payload or split it into the wrong
    /// fields. Other control characters become spaces for the same reason.
    static func sanitize(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3B: scalars.append(",")
            case 0x07: continue
            case 0x00...0x1F: scalars.append(" ")
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    static func osc777(title: String, body: String) -> String {
        "\u{1B}]777;notify;\(sanitize(title));\(sanitize(body))\u{07}"
    }
}
