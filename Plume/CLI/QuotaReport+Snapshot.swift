import Foundation

extension QuotaReport {
    @MainActor
    init(sources: QuotaWatchSources, installed: Set<AgentProviderKind>?, readsClaudeUsage: Bool, now: Date) {
        let snapshot = sources.claude.snapshot
        self.init(readsClaudeUsage ? snapshot : snapshot?.withoutEndpointReadings(), now: now)
        claudeInstalled = installed?.contains(.claudeCode)
        claudeLimitHit = sources.claude.hasQuotaRejection(at: now) ? true : nil
        if installed?.contains(.codex) != false {
            let store = sources.codex
            let windows = store.windows.map { window in
                Window(
                    label: window.timeframe ?? window.slot.rawValue.capitalized,
                    percentUsed: window.usedPercent, resetsAt: window.resetsAt,
                    percentElapsed: Self.elapsed(window.resetsAt, length: window.windowLength, now: now),
                    heardAt: store.receivedAt(for: window), isStale: store.isStale(window, now: now),
                    windowLength: window.windowLength
                )
            }
            let date = windows.compactMap(\.heardAt).max()
            codex = Provider(
                available: !windows.isEmpty, heardAt: date,
                isStale: date.map { QuotaFreshness.isStale(receivedAt: $0, now: now) }, windows: windows
            )
        }
        if installed?.contains(.antigravity) != false {
            let store = sources.antigravity
            let windows = store.windows.map { window in
                Window(
                    label: window.timeframe ?? window.id,
                    percentUsed: window.usedPercent, resetsAt: window.resetsAt,
                    percentElapsed: Self.elapsed(window.resetsAt, length: window.windowLength, now: now),
                    windowLength: window.windowLength
                )
            }
            antigravity = Provider(
                available: !windows.isEmpty || store.credits != nil, heardAt: store.receivedAt,
                isStale: store.receivedAt == nil ? nil : store.isStale(now: now),
                windows: windows, remainingCredits: store.credits?.remainingCredits
            )
        }
    }

    @MainActor
    private static func elapsed(_ reset: Date?, length: TimeInterval?, now: Date) -> Int? {
        guard let length else { return nil }
        return QuotaFreshness.pacing(resetsAt: reset, now: now, window: length).map { Int(($0 * 100).rounded()) }
    }

    @MainActor
    init(_ snapshot: QuotaSnapshot?, now: Date = .now) {
        guard let snapshot, snapshot.hasReading else {
            self = .empty
            return
        }
        let hasWindows = snapshot.rateLimit.fiveHour != nil || snapshot.rateLimit.sevenDay != nil
        let hasMissingWindow = (snapshot.rateLimit.fiveHour == nil && snapshot.fiveHourReceivedAt != nil)
            || (snapshot.rateLimit.sevenDay == nil && snapshot.sevenDayReceivedAt != nil)
        func window(_ window: RateLimitInfo.Window?, length: TimeInterval, heardAt: Date? = nil) -> Window? {
            guard let window else { return nil }
            return Window(
                percentUsed: Int((window.utilization * 100).rounded()), resetsAt: window.resetsAt,
                percentElapsed: Self.elapsed(window.resetsAt, length: length, now: now),
                heardAt: heardAt, isStale: heardAt.map { QuotaFreshness.isStale(receivedAt: $0, now: now) },
                windowLength: length
            )
        }
        let credit = snapshot.credit.map {
            Credit(
                usedCents: $0.usedCents, limitCents: $0.limitCents, remainingCents: $0.remainingCents,
                currency: $0.currency, resetsAt: $0.resetsAt, heardAt: snapshot.creditReceivedAt,
                isStale: QuotaFreshness.isCreditStale(snapshot, now: now)
            )
        }
        self.init(
            available: true,
            heardAt: snapshot.lastHeardAt,
            windowsHeardAt: hasWindows ? snapshot.receivedAt : nil,
            fiveHour: window(snapshot.rateLimit.fiveHour, length: QuotaWindowLength.fiveHour, heardAt: snapshot.fiveHourReceivedAt),
            sevenDay: window(snapshot.rateLimit.sevenDay, length: QuotaWindowLength.sevenDay, heardAt: snapshot.sevenDayReceivedAt),
            fable: window(snapshot.rateLimit.fable, length: QuotaWindowLength.sevenDay, heardAt: snapshot.fableHeardAt),
            isUsingOverage: snapshot.rateLimit.isUsingOverage,
            credit: credit,
            claudeWindowMissing: hasMissingWindow ? true : nil,
            isStale: QuotaFreshness.isStale(receivedAt: hasWindows ? snapshot.receivedAt : snapshot.lastHeardAt, now: now)
        )
    }
}
