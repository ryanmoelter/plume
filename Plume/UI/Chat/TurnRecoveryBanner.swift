import SwiftUI

/// The way out of a turn that ended on a usage limit, a classifier abort or
/// an early stop, floated above the composer until it is acted on or a new
/// turn starts. It reports a live property of the session, not a point in the
/// transcript, so it is chrome rather than a chat row.
struct TurnRecoveryBanner: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.openURL) private var openURL

    let tabID: UUID
    let onSwitchToManual: () -> Void

    var body: some View {
        if let session = AgentSessionManager.shared.existingSession(for: tabID) as? HeadlessSession,
           let reason = session.turnRecovery.reason {
            let recovery = session.turnRecovery
            Group {
                switch reason {
                case .usageLimit(let rateLimitType, let resetsAt):
                    usageLimit(recovery, rateLimitType: rateLimitType, resetsAt: resetsAt)
                case .classifierAbort:
                    classifierAbort(recovery)
                case .stoppedEarly(let cause):
                    stoppedEarly(recovery, cause: cause)
                }
            }
            .font(typography.caption.font)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(Glass.regular.tint(colors.surfaceTint), in: .rect(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
            .plumeID(
                AccessibilityID.turnRecoveryBanner,
                value: TurnRecoveryText.controlValue(reason, autoContinueAt: recovery.autoContinueAt)
            )
        }
    }

    private func usageLimit(_ recovery: TurnRecovery, rateLimitType: String?, resetsAt: Date?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hourglass")
                .imageScale(.small)
                .foregroundStyle(colors.attention)
            countdown(recovery, rateLimitType: rateLimitType, resetsAt: resetsAt)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Use a reset…", action: openReset)
                .buttonStyle(.borderless)
                .help("Spend a limit reset in Claude's usage settings")
                .plumeID(AccessibilityID.turnRecoveryUseReset, invoke: openReset)
            if recovery.autoContinueAt != nil {
                Button("Cancel", action: { recovery.cancel() })
                    .help("Don't continue at the reset")
                    .plumeID(AccessibilityID.turnRecoveryCancel, invoke: { recovery.cancel() })
            } else {
                Button("Dismiss", action: { recovery.cancel() })
                    .plumeID(AccessibilityID.turnRecoveryCancel, invoke: { recovery.cancel() })
            }
            Button("Continue now", action: { recovery.continueNow() })
                .buttonStyle(.borderedProminent)
                .help("Send “continue” to Claude now")
                .plumeID(AccessibilityID.turnRecoveryContinueNow, invoke: { recovery.continueNow() })
        }
    }

    @ViewBuilder
    private func countdown(_ recovery: TurnRecovery, rateLimitType: String?, resetsAt: Date?) -> some View {
        let limit = TurnRecoveryText.limitName(rateLimitType)
        if let target = recovery.autoContinueAt {
            TimelineView(CountdownSchedule(target: target)) { context in
                Text(TurnRecoveryText.usageLimitTitle(limit: limit, continuesAt: target, now: context.date))
                    .lineLimit(1)
                    .monospacedDigit()
            }
        } else {
            Text(TurnRecoveryText.usageLimitTitle(limit: limit, continuesAt: nil, now: Date()))
                .lineLimit(1)
        }
    }

    private func classifierAbort(_ recovery: TurnRecovery) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised")
                .imageScale(.small)
                .foregroundStyle(colors.danger)
            Text(TurnRecoveryText.classifierAbort)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Switch to Manual", action: switchToManual(recovery))
                .buttonStyle(.borderedProminent)
                .help("Ask before each action from now on")
                .plumeID(AccessibilityID.turnRecoverySwitchToManual, invoke: switchToManual(recovery))
            Button(action: { recovery.cancel() }) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .plumeID(AccessibilityID.turnRecoveryDismiss, invoke: { recovery.cancel() })
        }
    }

    private func stoppedEarly(_ recovery: TurnRecovery, cause: StoppedEarlyCause) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle")
                .imageScale(.small)
                .foregroundStyle(colors.attention)
            VStack(alignment: .leading, spacing: 2) {
                stoppedEarlyTitle(recovery, cause: cause)
                // The banner hides the generic error banner, so it carries the error's words.
                if let detail = recovery.coveredError, !detail.isEmpty {
                    Text(detail)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .emphasis(.secondary)
                        .help(detail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if recovery.autoContinueAt != nil {
                Button("Cancel", action: { recovery.cancelAutoContinue() })
                    .help("Don't resume on its own")
                    .plumeID(AccessibilityID.turnRecoveryCancel, invoke: { recovery.cancelAutoContinue() })
            } else {
                Button("Dismiss", action: { recovery.dismiss() })
                    .plumeID(AccessibilityID.turnRecoveryDismiss, invoke: { recovery.dismiss() })
            }
            Button("Resume", action: { recovery.continueNow() })
                .buttonStyle(.borderedProminent)
                .help("Ask Claude to continue where it left off")
                .plumeID(AccessibilityID.turnRecoveryResume, invoke: { recovery.continueNow() })
        }
    }

    @ViewBuilder
    private func stoppedEarlyTitle(_ recovery: TurnRecovery, cause: StoppedEarlyCause) -> some View {
        if let target = recovery.autoContinueAt {
            TimelineView(CountdownSchedule(target: target)) { context in
                Text(TurnRecoveryText.stoppedEarlyTitle(cause: cause, resumesAt: target, now: context.date))
                    .lineLimit(1)
                    .monospacedDigit()
            }
        } else {
            Text(TurnRecoveryText.stoppedEarlyTitle(cause: cause, resumesAt: nil, now: Date()))
                .lineLimit(1)
        }
    }

    private func switchToManual(_ recovery: TurnRecovery) -> () -> Void {
        {
            onSwitchToManual()
            recovery.cancel()
        }
    }

    private func openReset() {
        openURL(TurnRecovery.resetURL)
    }
}

/// Ticks at `target` less each whole minute while the countdown reads in
/// minutes, which is where the shown minute changes, then at `target` less
/// each whole second through the last minute. Anchoring to the target, not
/// to the previous tick, keeps a fractional start from shifting every tick.
nonisolated struct CountdownSchedule: TimelineSchedule {
    let target: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(upcoming: startDate, target: target)
    }

    nonisolated struct Entries: Sequence, IteratorProtocol {
        var upcoming: Date?
        let target: Date

        mutating func next() -> Date? {
            guard let current = upcoming else { return nil }
            upcoming = Self.entry(after: current, target: target)
            return current
        }

        /// The tolerance absorbs a `Date` subtraction landing a hair off a
        /// whole step, which would otherwise repeat the current tick.
        static func entry(after current: Date, target: Date) -> Date? {
            let tolerance = 1e-6
            let remaining = target.timeIntervalSince(current)
            guard remaining > tolerance else { return nil }
            let unit: TimeInterval = remaining > 60 + tolerance ? 60 : 1
            let stepsLeft = (remaining / unit - tolerance).rounded(.up) - 1
            return target.addingTimeInterval(-stepsLeft * unit)
        }
    }
}

/// The banner's words, apart from the view so they can be tested.
enum TurnRecoveryText {
    static let classifierAbort = "Auto mode blocked too many actions, so Claude stopped. In Manual mode, Claude asks you before each action instead."

    /// Past this, a countdown in hours reads worse than the reset's time.
    static let clockTimeThreshold: TimeInterval = 12 * 3600

    static func limitName(_ rateLimitType: String?) -> String? {
        switch rateLimitType {
        case "five_hour": "5-hour limit"
        case "seven_day": "weekly limit"
        default: nil
        }
    }

    static func usageLimitTitle(limit: String?, continuesAt: Date?, now: Date, calendar: Calendar = .current) -> String {
        let reached = limit.map { "\($0.prefix(1).uppercased())\($0.dropFirst()) reached" } ?? "Usage limit reached"
        guard let continuesAt else { return reached }
        // Whole seconds, so a tick a hair before its step still reads its own value.
        let remaining = continuesAt.timeIntervalSince(now).rounded()
        guard remaining > 0 else { return "\(reached) · Continuing…" }
        guard remaining <= clockTimeThreshold else {
            return "\(reached) · Continues \(clockTime(continuesAt, now: now, calendar: calendar))"
        }
        return "\(reached) · Continues in \(duration(remaining))"
    }

    /// Rounded up, so the countdown never reads zero before the send.
    static func duration(_ remaining: TimeInterval) -> String {
        guard remaining >= 60 else { return "\(max(1, Int(remaining.rounded(.up))))s" }
        let minutes = Int((remaining / 60).rounded(.up))
        let hours = minutes / 60
        return hours > 0 ? "\(hours)h \(minutes % 60)m" : "\(minutes)m"
    }

    static func clockTime(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(.dateTime.hour().minute())
        if calendar.isDate(date, inSameDayAs: now) { return "at \(time)" }
        return "\(date.formatted(.dateTime.weekday(.abbreviated))) at \(time)"
    }

    static func stoppedEarlyCause(_ cause: StoppedEarlyCause) -> String {
        switch cause {
        case .maxTokens: "output limit"
        case .maxTurns: "turn limit"
        case .apiError(let status?): "API error \(status)"
        case .apiError(nil): "API error"
        case .modelError: "model error"
        case .streamAborted: "stream aborted"
        case .exitedMidTurn: "Claude exited"
        case .cutOffByRelaunch: "Plume quit mid-reply"
        }
    }

    static func stoppedEarlyTitle(cause: StoppedEarlyCause, resumesAt: Date?, now: Date) -> String {
        let stopped = "Reply stopped early · \(stoppedEarlyCause(cause))"
        guard let resumesAt else { return stopped }
        let remaining = resumesAt.timeIntervalSince(now).rounded()
        guard remaining > 0 else { return "\(stopped) · Resuming…" }
        return "\(stopped) · Resuming in \(duration(remaining))"
    }

    static func causeToken(_ cause: StoppedEarlyCause) -> String {
        switch cause {
        case .maxTokens: "max-tokens"
        case .maxTurns: "max-turns"
        case .apiError(let status?): "api-error-\(status)"
        case .apiError(nil): "api-error"
        case .modelError: "model-error"
        case .streamAborted: "stream-aborted"
        case .exitedMidTurn: "exited-mid-turn"
        case .cutOffByRelaunch: "cut-off-by-relaunch"
        }
    }

    static func controlValue(_ reason: TurnRecoveryReason, autoContinueAt: Date?) -> String {
        let auto = autoContinueAt.map { " auto-continue=\(Int($0.timeIntervalSince1970))" } ?? ""
        switch reason {
        case .usageLimit(_, let resetsAt):
            let resets = resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? "unknown"
            return "usage-limit resets=\(resets)\(auto)"
        case .classifierAbort:
            return "classifier-abort"
        case .stoppedEarly(let cause):
            return "stopped-early cause=\(causeToken(cause))\(auto)"
        }
    }
}
