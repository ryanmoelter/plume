import Foundation

/// The three quota stores as `QuotaWatch` reads them.
@MainActor
struct QuotaWatchSources {
    var claude: QuotaStore = .shared
    var codex: CodexQuotaStore = .shared
    var antigravity: AntigravityQuotaStore = .shared

    func listen(_ changed: @escaping (AgentProviderKind, QuotaReadingEvent) -> Void) {
        claude.onReading = { changed(.claudeCode, $0) }
        codex.onReading = { changed(.codex, $0) }
        antigravity.onReading = { changed(.antigravity, $0) }
    }

    /// Every window the tab's provider reports, or with `date` only those
    /// recorded then. Codex's buckets and Antigravity's model groups name no
    /// model, so every one of them counts.
    func readings(for tab: TaskTab, recordedAt date: Date? = nil) -> [QuotaWatch.Reading] {
        switch tab.provider {
        case .claudeCode: claudeReadings(includesFable: Self.runsFable(tab), recordedAt: date)
        case .codex: codexReadings(recordedAt: date)
        case .antigravity: antigravityReadings(recordedAt: date)
        }
    }

    /// Whether use past 100% spends usage credits.
    func creditsAreOn(for provider: AgentProviderKind) -> Bool {
        guard provider.reportsQuotaCredits, let snapshot = claude.snapshot else { return false }
        if snapshot.rateLimit.isUsingOverage { return true }
        guard let credit = snapshot.credit, credit.isEnabled == true else { return false }
        return credit.remainingCents.map { $0 > 0 } ?? true
    }

    private func claudeReadings(includesFable: Bool, recordedAt date: Date?) -> [QuotaWatch.Reading] {
        guard let snapshot = claude.snapshot else { return [] }
        let limits = snapshot.rateLimit
        let windows: [(id: String, label: String, window: RateLimitInfo.Window?, length: TimeInterval, heardAt: Date)] = [
            ("5h", "5h", limits.fiveHour, QuotaWindowLength.fiveHour, snapshot.receivedAt),
            ("7d", "7d", limits.sevenDay, QuotaWindowLength.sevenDay, snapshot.receivedAt),
            ("fable", "Fable 7d", includesFable ? limits.fable : nil, QuotaWindowLength.sevenDay, snapshot.fableHeardAt)
        ]
        return windows.compactMap { id, label, window, length, heardAt in
            guard let window, date == nil || date == heardAt else { return nil }
            return .init(
                id: id, label: label, percent: Int((window.utilization * 100).rounded()),
                resetsAt: window.resetsAt, length: length
            )
        }
    }

    private func codexReadings(recordedAt date: Date?) -> [QuotaWatch.Reading] {
        codex.windows.compactMap { window in
            guard date == nil || date == codex.receivedAt(for: window) else { return nil }
            let slot = window.slot.rawValue
            return .init(
                // By length, because the server moves a window between slots.
                id: "\(window.bucketID ?? ""):\(window.durationMinutes.map(String.init) ?? slot)",
                label: window.timeframe ?? slot.capitalized,
                percent: window.usedPercent, resetsAt: window.resetsAt, length: window.windowLength,
                group: window.bucketID ?? ""
            )
        }
    }

    private func antigravityReadings(recordedAt date: Date?) -> [QuotaWatch.Reading] {
        guard date == nil || date == antigravity.receivedAt else { return [] }
        return antigravity.windows.map { window in
            .init(
                id: window.id, label: window.timeframe ?? window.id,
                percent: window.usedPercent, resetsAt: window.resetsAt, length: window.windowLength,
                group: window.groupName
            )
        }
    }

    private static func runsFable(_ tab: TaskTab) -> Bool {
        let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
        return (session?.model ?? tab.model)?.id.localizedCaseInsensitiveContains("fable") == true
    }
}

extension AgentProviderKind {
    var quotaName: String {
        switch self {
        case .claudeCode: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    /// Whether its quota readings say that usage credits are on. Antigravity
    /// reports a credit balance, but not whether going over spends it.
    var reportsQuotaCredits: Bool { self == .claudeCode }
}
