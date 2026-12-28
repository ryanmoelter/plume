#if DEBUG
import AppKit
import SwiftUI

/// What `injectUsage` does to the stores, apart from the control server so a
/// test can run it against its own.
@MainActor
enum UsageInjection {
    static func apply(
        _ params: InjectUsageParams,
        store: QuotaStore,
        settings: AppSettings,
        poller: ClaudeUsagePoller,
        codex: CodexQuotaStore,
        antigravity: AntigravityQuotaStore,
        now: Date = Date()
    ) throws -> InjectUsageResult {
        try params.validate()
        let provider = try params.providerKind()
        // An animated insertion waits on the display cycle, which stops while
        // the display sleeps, so the row would show the old state.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let endsEveryInjection = params.provider == nil && !params.hasReadings
            if provider == .claudeCode { inject(params, store: store, poller: poller, now: now) }
            if provider == .codex || endsEveryInjection { inject(params, into: codex, now: now) }
            if provider == .antigravity || endsEveryInjection { inject(params, into: antigravity, now: now) }
            if let alwaysShow = params.alwaysShow {
                settings.alwaysShowsCreditAndFableQuota = alwaysShow
            }
        }
        switch provider {
        case .claudeCode: break
        case .codex:
            return InjectUsageResult(codex.windows.map { ($0.durationMinutes, $0.utilization, $0.resetsAt) }, settings: settings)
        case .antigravity:
            return InjectUsageResult(antigravity.windows.map { ($0.durationMinutes, $0.utilization, $0.resetsAt) }, settings: settings)
        }
        return InjectUsageResult(store.snapshot, promotion: store.promotion, rejectedLimit: store.rejectedLimit(at: now), settings: settings, now: store.now)
    }

    private static func inject(_ params: InjectUsageParams, store: QuotaStore, poller: ClaudeUsagePoller, now: Date) {
        guard params.hasReadings else {
            poller.endInjection()
            return
        }
        let cents = InjectUsageParams.cents
        let window = { (utilization: Double?, resetsInHours: Double?) in
            utilization.map { utilization in
                RateLimitInfo.Window(utilization: utilization, resetsAt: resetsInHours.map { now.addingTimeInterval($0 * 3600) })
            }
        }
        let fable = window(params.fable, params.fableResetsInHours)
        let hasCredit = params.creditUsed != nil || params.creditLimit != nil || params.creditBalance != nil
        let credit = hasCredit
            ? UsageCredit(
                usedCents: cents(params.creditUsed),
                limitCents: cents(params.creditLimit),
                balanceCents: cents(params.creditBalance),
                isEnabled: true,
                currency: "USD",
                resetsAt: params.creditResetsInDays.map { now.addingTimeInterval($0 * 86_400) }
            )
            : nil
        let limit: QuotaStore.InjectedLimit = switch params.limitHit {
        case nil: .unchanged
        case .some(InjectUsageParams.noLimit): .allowed
        case let rateLimitType?:
            .rejected(
                rateLimitType: rateLimitType,
                resetsAt: params.limitResetsInMinutes.map { now.addingTimeInterval($0 * 60) }
            )
        }
        poller.isSuspended = true
        store.inject(
            fable: fable, credit: credit, isUsingOverage: params.isUsingOverage,
            clearsWindows: params.clearWindows == true,
            fiveHour: window(params.fiveHour, params.fiveHourResetsInHours),
            sevenDay: window(params.sevenDay, params.sevenDayResetsInHours),
            promotion: promotion(in: params, now: now), limit: limit, at: now
        )
    }

    private static func promotion(in params: InjectUsageParams, now: Date) -> ClaudePromotion? {
        guard let rate = params.promoMultiplier, let ago = params.promoStartedHoursAgo,
              let remaining = params.promoEndsInHours else { return nil }
        let end = now.addingTimeInterval(remaining * 3600)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/Los_Angeles")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = formatter.timeZone
        formatter.dateFormat = calendar.component(.minute, from: end) == 0 ? "MMM d, ha" : "MMM d, h:mma"
        formatter.amSymbol = "am"
        formatter.pmSymbol = "pm"
        let label = "\(rate.formatted(.number.locale(Locale(identifier: "en_US_POSIX"))))x usage until \(formatter.string(from: end)) PT"
        return ClaudePromotion(startsAt: now.addingTimeInterval(-ago * 3600), endsAt: end, multiplier: rate, label: label)
    }

    private static let fiveHourMinutes = 300
    private static let sevenDayMinutes = 10_080

    private typealias FakeWindow = (minutes: Int, percent: Int, resetsAt: Date?)

    private static func windows(in params: InjectUsageParams, now: Date) -> [FakeWindow] {
        [
            (fiveHourMinutes, params.fiveHour, params.fiveHourResetsInHours),
            (sevenDayMinutes, params.sevenDay, params.sevenDayResetsInHours)
        ].compactMap { minutes, utilization, resetsInHours in
            utilization.map {
                (minutes, Int(($0 * 100).rounded()), resetsInHours.map { now.addingTimeInterval($0 * 3600) })
            }
        }
    }

    private static func inject(_ params: InjectUsageParams, into store: CodexQuotaStore, now: Date) {
        guard params.hasReadings else { return store.endInjection() }
        var shown = params.clearWindows == true ? [] : store.windows
        for fake in windows(in: params, now: now) {
            let index = shown.firstIndex { $0.durationMinutes == fake.minutes }
            let current = index.map { shown[$0] }
            let window = CodexQuotaWindow(
                bucketID: current.map(\.bucketID) ?? "codex",
                bucketName: current?.bucketName,
                slot: current?.slot ?? (fake.minutes == fiveHourMinutes ? .primary : .secondary),
                usedPercent: fake.percent,
                durationMinutes: fake.minutes,
                resetsAt: fake.resetsAt
            )
            if let index { shown[index] = window } else { shown.append(window) }
        }
        store.inject(windows: shown, at: now)
    }

    private static func inject(_ params: InjectUsageParams, into store: AntigravityQuotaStore, now: Date) {
        guard params.hasReadings else { return store.endInjection() }
        var shown = params.clearWindows == true ? [] : store.windows
        for fake in windows(in: params, now: now) {
            let index = shown.firstIndex { $0.durationMinutes == fake.minutes }
            let current = index.map { shown[$0] }
            let label = fake.minutes == fiveHourMinutes ? "5h" : "7d"
            let window = AntigravityQuotaWindow(
                id: current?.id ?? "injected-\(label)",
                groupName: current?.groupName ?? "Gemini",
                bucketName: current?.bucketName ?? label,
                description: current?.description,
                windowLabel: current?.windowLabel ?? label,
                usedPercent: fake.percent,
                remainingAmount: nil,
                durationMinutes: fake.minutes,
                resetsAt: fake.resetsAt
            )
            if let index { shown[index] = window } else { shown.append(window) }
        }
        store.inject(windows: shown, credits: store.credits, at: now)
    }

    /// Brings every window's SwiftUI content, and so the control registry,
    /// up to date with a state change without waiting on the display cycle.
    /// A control the change inserts registers from `onAppear`, which SwiftUI
    /// delivers on a main-queue turn after the layout that inserts it.
    static func settle(_ windows: [NSWindow]) async {
        let layout = { for window in windows { window.contentView?.layoutSubtreeIfNeeded() } }
        layout()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        layout()
    }
}

extension InjectUsageResult {
    /// A provider that reports only windows.
    init(_ windows: [(minutes: Int?, utilization: Double, resetsAt: Date?)], settings: AppSettings) {
        let fiveHour = windows.first { $0.minutes == 300 }
        let sevenDay = windows.first { $0.minutes == 10_080 }
        self.init(
            fiveHour: fiveHour?.utilization,
            fiveHourResetsAt: fiveHour?.resetsAt?.timeIntervalSince1970,
            sevenDay: sevenDay?.utilization,
            sevenDayResetsAt: sevenDay?.resetsAt?.timeIntervalSince1970,
            isUsingOverage: false,
            hasWindows: !windows.isEmpty,
            readsUsage: settings.readsClaudeUsage,
            alwaysShow: settings.alwaysShowsCreditAndFableQuota,
            shows: []
        )
    }

    init(_ snapshot: QuotaSnapshot?, promotion: ClaudePromotion? = nil, rejectedLimit: RejectedLimit?, settings: AppSettings, now: Date) {
        let dollars = { (cents: Int?) in cents.map { Double($0) / 100 } }
        let epochSeconds = { (date: Date?) in date?.timeIntervalSince1970 }
        let extras = SidebarQuotaExtras(snapshot: snapshot, alwaysShows: settings.alwaysShowsCreditAndFableQuota,
            readsUsage: settings.readsClaudeUsage, now: now
        )
        var shows: [String] = []
        if extras.showsFable { shows.append("fable") }
        if extras.showsCredit { shows.append("credit") }
        self.init(
            promoMultiplier: promotion?.multiplier,
            promoStartsAt: epochSeconds(promotion?.startsAt),
            promoEndsAt: epochSeconds(promotion?.endsAt),
            fable: snapshot?.rateLimit.fable?.utilization,
            fiveHour: snapshot?.rateLimit.fiveHour?.utilization,
            fiveHourResetsAt: epochSeconds(snapshot?.rateLimit.fiveHour?.resetsAt),
            sevenDay: snapshot?.rateLimit.sevenDay?.utilization,
            sevenDayResetsAt: epochSeconds(snapshot?.rateLimit.sevenDay?.resetsAt),
            limitHit: rejectedLimit.map { $0.rateLimitType ?? "rejected" },
            limitResetsAt: epochSeconds(rejectedLimit?.resetsAt),
            creditUsed: dollars(snapshot?.credit?.usedCents),
            creditLimit: dollars(snapshot?.credit?.limitCents),
            creditBalance: dollars(snapshot?.credit?.balanceCents),
            isUsingOverage: snapshot?.rateLimit.isUsingOverage ?? false,
            hasWindows: snapshot.map { $0.rateLimit.fiveHour != nil || $0.rateLimit.sevenDay != nil } ?? false,
            readsUsage: settings.readsClaudeUsage,
            alwaysShow: settings.alwaysShowsCreditAndFableQuota,
            shows: shows
        )
    }
}
#endif
