import Foundation

nonisolated struct QuotaSuggestion: Codable, Equatable, Sendable {
    let provider: String?
    let reason: String

    let pace: [String: ProviderPace]

    struct ProviderPace: Codable, Equatable, Sendable {
        let status: String
        let eligible: Bool
        let window: String?
        let percentUsed: Int?
        let percentElapsed: Int?
    }

    private static let ordinaryReason = "It has more room at the current pace."

    var line: String {
        guard let provider else { return "Recommendation: No recommendation. \(reason)" }
        let action = "Recommendation: Use \(provider.capitalized) for new work."
        return reason == Self.ordinaryReason ? action : "\(action) \(reason)"
    }

    private struct Pace: Comparable {
        let used: Int
        let elapsed: Int
        let resetFraction: Double?
        var weight: Double {
            guard let resetFraction else { return 1 }
            return resetFraction * resetFraction
        }
        var adjusted: Int { used < 5 ? 0 : used }
        var difference: Int { adjusted - elapsed }

        static func < (lhs: Self, rhs: Self) -> Bool {
            let left = Double((lhs.adjusted + 5) * (rhs.elapsed + 5)) * lhs.weight
            let right = Double((rhs.adjusted + 5) * (lhs.elapsed + 5)) * rhs.weight
            return left == right ? lhs.difference < rhs.difference : left < right
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            !(lhs < rhs) && !(rhs < lhs)
        }
    }

    private struct Reading {
        var pace: Pace?
        var detail = ""
        var beforeReset: (pace: Pace, window: String)?
        var window: String?
        var full = false
        var percentUsed: Int?
        var percentElapsed: Int?

        func providerPace(allowed: Bool = true) -> ProviderPace {
            ProviderPace(status: pace != nil ? "known" : (full ? "full" : "unknown"),
                         eligible: allowed && pace != nil, window: window, percentUsed: percentUsed ?? pace?.used, percentElapsed: percentElapsed ?? pace?.elapsed)
        }
    }

    static func evaluate(_ report: QuotaReport, now: Date) -> Self {
        let claudeDate = report.windowsHeardAt ?? report.heardAt
        let claude: Reading
        if report.claudeInstalled == false {
            claude = Reading(detail: "Claude is not installed")
        } else if report.claudeLimitHit == true {
            claude = Reading(detail: "Claude has reached its usage limit", full: true)
        } else if report.available, report.isUsingOverage, report.isStale != true, fresh(claudeDate, now: now) {
            claude = Reading(detail: "Claude is using overage", full: true)
        } else if report.claudeWindowMissing == true {
            claude = Reading(detail: "Claude quota is unknown (missing account window)")
        } else if report.fiveHour == nil && report.sevenDay == nil && report.fable != nil {
            claude = Reading(detail: "Claude quota is unknown (no account-wide reading)")
        } else {
            let windows = [("5h", report.fiveHour), ("7d", report.sevenDay), ("Fable 7d", report.fable)]
            claude = reading("Claude", available: report.available, date: claudeDate, stale: report.isStale,
                             windows: windows.compactMap { label, window in window.map { (label, $0) } }, now: now)
        }

        let codex: Reading
        if let data = report.codex {
            codex = reading("Codex", available: data.available, date: data.heardAt, stale: data.isStale,
                            windows: data.windows.map { ($0.label ?? "window", $0) }, now: now)
        } else {
            codex = Reading(detail: report.claudeInstalled == nil ? "Codex quota is unknown" : "Codex is not installed")
        }

        let provider: String?
        switch (claude.pace, codex.pace) {
        case let (a?, b?): provider = a == b ? nil : (a < b ? "claude" : "codex")
        case (_?, nil): provider = "claude"
        case (nil, _?): provider = "codex"
        default: provider = nil
        }
        var summaries: [String: ProviderPace] = [:]
        if report.claudeInstalled != false { summaries["claude"] = claude.providerPace() }
        if report.codex != nil { summaries["codex"] = codex.providerPace() }
        if let data = report.antigravity {
            summaries["antigravity"] = reading("Antigravity", available: data.available, date: data.heardAt,
                stale: data.isStale, windows: data.windows.map { ($0.label ?? "window", $0) }, now: now).providerPace(allowed: false)
        }
        let reason: String
        if let provider {
            let chosen = provider == "claude" ? claude : codex
            let other = provider == "claude" ? codex : claude
            if other.pace == nil {
                reason = "\(other.detail)."
            } else if let original = chosen.beforeReset, let alternative = other.pace, original.pace >= alternative {
                reason = "Its \(original.window) quota resets soon."
            } else {
                reason = ordinaryReason
            }
        } else if claude.pace != nil {
            reason = "Claude and Codex have equal room at the current pace."
        } else {
            reason = "\(claude.detail). \(codex.detail)."
        }
        return Self(provider: provider, reason: reason, pace: summaries)
    }

    private static func fresh(_ date: Date?, now: Date) -> Bool {
        guard let date else { return false }
        return (0...1800).contains(now.timeIntervalSince(date))
    }

    private static func reading(_ name: String, available: Bool, date: Date?, stale: Bool?,
                                windows: [(String, QuotaReport.Window)], now: Date) -> Reading {
        guard available, !windows.isEmpty else { return Reading(detail: "\(name) quota is unknown (no reading)") }
        var worst: (pace: Pace, window: String)?
        var beforeReset: (pace: Pace, window: String)?
        var unknown: Reading?
        for (label, window) in windows {
            let safeLabel = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let subject = "\(name) \(safeLabel)"
            guard window.isFresh(date: date, stale: stale, now: now) else {
                unknown = Reading(detail: "\(subject) quota is unknown (no fresh reading)", window: safeLabel)
                continue
            }
            guard let reset = window.resetsAt, reset > now, (0...100).contains(window.percentUsed) else {
                unknown = Reading(detail: "\(subject) quota is unknown (invalid usage or reset)", window: safeLabel)
                continue
            }
            let elapsed = window.percentElapsed.flatMap { (0...100).contains($0) ? $0 : nil }
            if window.percentUsed == 100 || (window.isNearlyFull && reset.timeIntervalSince(now) > 300) {
                let capacity = window.percentUsed == 100 ? "full" : "nearly full"
                return Reading(detail: "\(subject) quota is \(capacity)", window: safeLabel, full: true,
                               percentUsed: window.percentUsed, percentElapsed: elapsed)
            }
            guard let elapsed else {
                unknown = Reading(detail: "\(subject) quota is unknown (missing or invalid elapsed time)", window: safeLabel,
                                  percentUsed: window.percentUsed)
                continue
            }
            let pace = Pace(used: window.percentUsed, elapsed: elapsed, resetFraction: window.resetFractionRemaining(now: now))
            if pace.resetFraction != nil {
                let original = Pace(used: pace.used, elapsed: elapsed, resetFraction: nil)
                if beforeReset.map({ $0.pace < original }) ?? true { beforeReset = (original, safeLabel) }
            }
            if let worst, worst.pace >= pace { continue }
            worst = (pace, safeLabel)
        }
        if let unknown { return unknown }
        if let worst { return Reading(pace: worst.pace, beforeReset: beforeReset, window: worst.window) }
        return Reading(detail: "\(name) quota is unknown")
    }
}
