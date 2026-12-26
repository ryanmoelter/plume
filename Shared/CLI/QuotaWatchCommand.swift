import Foundation

/// What `plume quota watch` prints: the calling tab's watch as it now stands.
nonisolated struct QuotaWatchReport: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        /// "5h", "Fable 7d", "Gemini 5h".
        var label: String
        /// 0–100.
        var percentUsed: Int
        var resetsAt: Date?
        /// The thresholds that can still fire before this window resets.
        var ahead: [Int]
    }

    enum FullUsageRule: String, Codable, Sendable {
        case onlyWithCredits
        /// The provider doesn't say whether credits are on.
        case never
    }

    /// The provider's name, such as "Claude".
    var provider: String
    var windows: [Window]
    /// The label of the window whose reset ends the watch.
    var endWindow: String?
    var endsAt: Date?
    /// Whether the provider counts groups of models apart.
    var groupsEndApart = false
    var isQuiet: Bool
    /// Nil when 100 is not among the thresholds.
    var fullUsage: FullUsageRule?

    func text(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var lines = ["Watching the \(provider) quota for this tab."]
        if windows.isEmpty { lines.append("No reading yet; alerts start with the first one.") }
        for window in windows {
            let alerts = window.ahead.isEmpty
                ? "no alerts left before it resets"
                : "alerts at \(window.ahead.map { "\($0)%" }.joined(separator: ", "))"
            let reset = QuotaReport.resetSuffix(window.resetsAt, now: now, timeZone: timeZone)
            lines.append("\(window.label): \(window.percentUsed)% used\(reset); \(alerts)")
        }
        switch fullUsage {
        case .onlyWithCredits: lines.append("The 100% alert comes only while usage credits are on.")
        case .never: lines.append("No alert comes at 100%, because \(provider) doesn't say whether usage credits are on.")
        case nil: break
        }
        let end = "The watch ends when the \(endWindow ?? "shortest") window resets"
        lines.append(endsAt == nil ? "\(end); its reset time isn't known yet." : "\(end).")
        if groupsEndApart { lines.append("Each model group's alerts stop when its own shortest window resets.") }
        lines.append(isQuiet
            ? "Quiet: an alert never starts a turn; if you are idle it comes with your next one."
            : "An alert starts a turn if you are idle.")
        return lines.joined(separator: "\n")
    }
}

nonisolated enum QuotaWatchCommand {
    /// Why this process can't change the watch of the tab it names, or nil.
    /// A subagent's tab belongs to the agent that started it.
    static func refusal(environment: [String: String]) -> String? {
        environment[CLISocket.subagentEnvironmentKey] == nil ? nil : subagentRefusal
    }

    static let subagentRefusal =
        "a subagent can't watch the quota, because the watch belongs to the tab of the agent that started it"

    /// Sorted, each once. Nil unless every value is a whole percentage from 1 to 100.
    static func thresholds(_ values: [Int?]) -> [Int]? {
        guard !values.isEmpty, values.allSatisfy({ $0.map((1...100).contains) ?? false }) else { return nil }
        return Set(values.compactMap(\.self)).sorted()
    }

    static func endedText(wasWatching: Bool) -> String {
        wasWatching ? "Stopped watching the quota for this tab." : "This tab wasn't watching the quota."
    }
}

nonisolated extension CLIRequest {
    struct WatchQuota: Codable, Equatable, Sendable {
        /// The calling tab, whose agent gets the alerts.
        var tabID: UUID
        /// Percentages, or nil for the defaults.
        var thresholds: [Int]?
        /// Never starts a turn.
        var quiet: Bool
    }

    struct UnwatchQuota: Codable, Equatable, Sendable {
        var tabID: UUID
    }
}

nonisolated extension CLICommandLine {
    static let quotaUsage = """
        usage: plume quota [--json]
               plume quota watch [--at 70,90] [--quiet]
               plume quota unwatch
        """

    static func parseQuota(_ arguments: [String]) throws -> CLIInvocation {
        switch arguments.first {
        case "watch":
            return try parseQuotaWatch(arguments.dropFirst())
        case "unwatch":
            guard let extra = arguments.dropFirst().first else { return .quotaUnwatch }
            throw unexpectedQuotaArgument(extra)
        default:
            break
        }
        var json = false
        for argument in arguments {
            guard argument == "--json" else { throw unexpectedQuotaArgument(argument) }
            json = true
        }
        return .quota(json: json)
    }

    private static func parseQuotaWatch(_ arguments: ArraySlice<String>) throws -> CLIInvocation {
        var thresholds: [Int]?
        var quiet = false
        var rest = arguments
        while let argument = rest.popFirst() {
            switch argument {
            case "--quiet":
                quiet = true
            case "--at":
                guard let value = rest.popFirst() else {
                    throw CLIUsageError(message: "--at needs a value", usage: quotaUsage)
                }
                thresholds = try parseThresholds(value)
            default:
                throw unexpectedQuotaArgument(argument)
            }
        }
        return .quotaWatch(thresholds: thresholds, quiet: quiet)
    }

    private static func parseThresholds(_ value: String) throws -> [Int] {
        let values = value.split(separator: ",", omittingEmptySubsequences: false).map {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
        guard let thresholds = QuotaWatchCommand.thresholds(values) else {
            throw CLIUsageError(message: "--at takes percentages from 1 to 100, such as 70,90", usage: quotaUsage)
        }
        return thresholds
    }

    private static func unexpectedQuotaArgument(_ argument: String) -> CLIUsageError {
        if argument == "-h" || argument == "--help" { return CLIUsageError(message: nil, usage: quotaUsage) }
        return CLIUsageError(message: "unexpected argument '\(argument)'", usage: quotaUsage)
    }
}
