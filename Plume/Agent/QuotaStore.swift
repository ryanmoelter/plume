import AppKit
import Foundation
import Observation

/// The account's 5h, 7d and Fable quota windows and its usage-credit spend,
/// shared by every chat.
///
/// The windows are a property of the account, not of a conversation, but they
/// only arrive as `rate_limit_event` messages inside whichever session happens
/// to be taking a turn. A chat that has not heard in an hour would otherwise
/// show an hour-old reading, so every session records what it hears here and
/// every view reads from here.
///
/// There is no key: the quotas are global.
///
/// The latest reading persists across launches, so the meters show the
/// last-known quota before any session has taken a turn.
@MainActor
@Observable
final class QuotaStore {
    static let shared = QuotaStore(
        defaults: QuotaPersistence.sharedDefaults(),
        acceptsUsageReadings: AppSettings.shared.readsClaudeUsage
    )

    private(set) var promotion: ClaudePromotion?
    @ObservationIgnored private(set) var lastPromotion: ClaudePromotion?
    private static let promotionKey = "lastClaudePromotion"

    private(set) var snapshot: QuotaSnapshot?

    /// Advanced by the tick so the reset labels stay current while no message
    /// is arriving. Views read it instead of `Date()` so their rendering stays
    /// a function of observable state.
    private(set) var now = Date()

    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var focusObservers: [NSObjectProtocol] = []
    /// Nil keeps the store in memory only, which is what tests want.
    @ObservationIgnored private let defaults: UserDefaults?
    static let defaultsKey = "claudeQuotaSnapshot"

    /// False while checking usage is off: what `get_usage` reports, credit and
    /// its Fable window, is then neither kept nor recorded. The stream's Fable
    /// window is unaffected.
    @ObservationIgnored private(set) var acceptsUsageReadings: Bool

    @ObservationIgnored var onReading: ((QuotaReadingEvent) -> Void)?

    init(defaults: UserDefaults? = nil, now: Date = Date(), acceptsUsageReadings: Bool = true) {
        self.defaults = defaults
        self.now = now
        self.acceptsUsageReadings = acceptsUsageReadings
        lastPromotion = defaults?.data(forKey: Self.promotionKey)
            .flatMap { try? JSONDecoder().decode(ClaudePromotion.self, from: $0) }
        snapshot = defaults?.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(QuotaSnapshot.self, from: $0) }?
            .restored(now: now)
        if !acceptsUsageReadings, let loaded = snapshot, loaded.hasEndpointReadings {
            persist(loaded.withoutEndpointReadings())
        }
    }

    /// Follows the Settings toggle. Turning it off deletes the credit and
    /// `get_usage` Fable readings, in memory and on disk.
    func setAcceptsUsageReadings(_ accepts: Bool) {
        acceptsUsageReadings = accepts
        if !accepts {
            promotion = nil
#if DEBUG
            injection?.realPromotion = nil
#endif
            forgetEndpointReadings()
        }
    }

    func recordPromotion(_ reading: ClaudePromotion?) {
        guard acceptsUsageReadings else { return }
#if DEBUG
        guard injection == nil else { return }
#endif
        promotion = reading
        guard let reading, lastPromotion != reading else { return }
        lastPromotion = reading
        if let data = try? JSONEncoder().encode(reading) {
            defaults?.set(data, forKey: Self.promotionKey)
        }
    }

    /// The latest `rejected` limit the stream reported, kept in memory only.
    /// Read it through `rejectedLimit`, which drops one whose reset has passed.
    private var latestRejection: RejectedLimit? = nil
    private var latestOverageRejection: RejectedLimit?

    /// The usage limit the account is held at, or nil once the stream says
    /// `allowed`, overage takes over, or the limit's reset time passes.
    var rejectedLimit: RejectedLimit? { rejectedLimit(at: now) }

    /// `now` advances only once a minute, so a countdown that has to land on
    /// the reset asks with its own clock.
    func rejectedLimit(at date: Date) -> RejectedLimit? {
        guard let latestRejection else { return nil }
        if let resetsAt = latestRejection.resetsAt, resetsAt <= date { return nil }
        return latestRejection
    }

    func hasQuotaRejection(at date: Date) -> Bool {
        if rejectedLimit(at: date) != nil { return true }
        guard let latestOverageRejection else { return false }
        return latestOverageRejection.resetsAt.map { $0 > date } ?? true
    }

    func record(_ rateLimit: RateLimitInfo, at date: Date = Date()) {
        recordLimit(rateLimit)
        let hasWindows = rateLimit.fiveHour != nil || rateLimit.sevenDay != nil
        // Track omissions for the CLI without keeping the old window in the meters.
        guard hasWindows || rateLimit.fable != nil else { return }
        let previous = snapshot
        var previousWindows = previous
#if DEBUG
        if let injection { previousWindows = injection.baseline }
#endif
        var next = hasWindows
            ? (previousWindows ?? .empty(at: date)).mergingWindows(
                fiveHour: rateLimit.fiveHour, sevenDay: rateLimit.sevenDay,
                isUsingOverage: rateLimit.isUsingOverage, at: date, retainsWindows: false
            )
            : previous ?? .empty(at: date)
        next.credit = previous?.credit
        next.creditReceivedAt = previous?.creditReceivedAt
        if let fable = rateLimit.fable {
            next = next.with(fable: fable, receivedAt: date)
            next.fableSource = .stream
        } else if let previous {
            // Only a Fable turn reports the Fable window.
            next = next.with(fable: previous.rateLimit.fable, receivedAt: previous.fableReceivedAt)
            next.fableSource = previous.fableSource
        }
#if DEBUG
        if hasWindows, let injection {
            self.injection?.overridesOverage = false
            self.injection?.replacesWindows = false
            self.injection?.baseline = (injection.baseline ?? .empty(at: date)).withWindows(of: next)
        }
#endif
        persist(next)
        now = date
        reportRecorded(at: date)
    }

    /// While a driver's readings stand in, a real one changes no watch.
    private func reportRecorded(at date: Date) {
#if DEBUG
        guard injection == nil else { return }
#endif
        onReading?(.recorded(at: date))
    }

    private func recordLimit(_ rateLimit: RateLimitInfo) {
        guard let status = rateLimit.status else { return }
        // A server throttle reports a bare `rejected`, which says nothing about the account.
        if status == .rejected, rateLimit.rateLimitType == nil, rateLimit.resetsAt == nil { return }
        let limit = rateLimit.isBlocked ? RejectedLimit(rateLimit) : nil
        latestOverageRejection = status == .rejected && limit == nil ? RejectedLimit(rateLimit) : nil
#if DEBUG
        injection?.realRejection = limit
        injection?.realOverageRejection = latestOverageRejection
#endif
        setRejection(limit)
    }

    private func setRejection(_ limit: RejectedLimit?) {
        guard latestRejection != limit else { return }
        latestRejection = limit
    }

    /// A `get_usage` reading: the credit spend and the Fable window the
    /// stream never brings, and the 5h and 7d windows between turns, unless a
    /// stream reading newer than the request has them.
    /// `date` is when the request was sent, so a stream reading that arrives
    /// while it is in flight is newer than the reply.
    ///
    /// A reply without a Fable row or with no enabled credit clears that
    /// reading: `get_usage` answers for the whole account, so absence is an
    /// answer.
    func record(_ usage: ClaudeUsageReading, at date: Date = Date()) {
        guard acceptsUsageReadings else { return }
        let credit = usage.credit?.isEnabled == false ? nil : usage.credit
        let hasWindows = usage.fiveHour != nil || usage.sevenDay != nil
        guard snapshot != nil || hasWindows || usage.fable != nil || credit != nil else { return }
        var next = snapshot ?? .empty(at: date)
        if hasWindows, next.receivedAt <= date {
            next = next.mergingWindows(
                fiveHour: usage.fiveHour, sevenDay: usage.sevenDay,
                isUsingOverage: next.rateLimit.isUsingOverage && next.restored(now: date).rateLimit.isUsingOverage,
                at: date
            )
        }
        if next.fableHeardAt <= date {
            next = next.with(fable: usage.fable, receivedAt: date)
            next.fableSource = usage.fable == nil ? nil : .endpoint
        }
        next.credit = credit
        next.creditReceivedAt = credit == nil ? nil : date
        persist(next)
        reportRecorded(at: date)
    }

    /// Drops what only `get_usage` reports, for when reading it is
    /// turned off. A Fable window the stream reported stays.
    func forgetEndpointReadings() {
        guard let snapshot else { return }
#if DEBUG
        let baseline = injection?.baseline?.withoutEndpointReadings()
        injection?.baseline = baseline
#endif
        persist(snapshot.withoutEndpointReadings())
    }

#if DEBUG
    /// What a driver's injected reading replaced, so the readings on disk
    /// stay the real ones.
    private struct Injection {
        var baseline: QuotaSnapshot?
        var overridesOverage = false
        var replacesWindows = false
        var realPromotion: ClaudePromotion?
        var realRejection: RejectedLimit?
        var realOverageRejection: RejectedLimit?
    }

    @ObservationIgnored private var injection: Injection?

    enum InjectedLimit: Equatable {
        case unchanged
        case allowed
        /// A nil `resetsAt` falls back to the named window's reset.
        case rejected(rateLimitType: String, resetsAt: Date?)
    }

    /// Seeds the Fable window and credit for a driver; nil clears either.
    /// `clearsWindows` drops the 5h and 7d windows, for a row that has only
    /// heard from `get_usage`. A nil `fiveHour` or `sevenDay` keeps the
    /// window shown.
    func inject(
        fable: RateLimitInfo.Window?,
        credit: UsageCredit?,
        isUsingOverage: Bool?,
        clearsWindows: Bool = false,
        fiveHour: RateLimitInfo.Window? = nil,
        sevenDay: RateLimitInfo.Window? = nil,
        promotion: ClaudePromotion? = nil,
        limit: InjectedLimit = .unchanged,
        at date: Date = Date()
    ) {
        if injection == nil {
            injection = Injection(
                baseline: snapshot, realPromotion: self.promotion,
                realRejection: latestRejection, realOverageRejection: latestOverageRejection
            )
        }
        self.promotion = promotion
        if isUsingOverage != nil { injection?.overridesOverage = true }
        let setsWindows = fiveHour != nil || sevenDay != nil
        if clearsWindows || setsWindows { injection?.replacesWindows = true }
        let base = snapshot ?? .empty(at: date)
        let windows = RateLimitInfo(
            fiveHour: clearsWindows ? nil : fiveHour ?? base.rateLimit.fiveHour,
            sevenDay: clearsWindows ? nil : sevenDay ?? base.rateLimit.sevenDay,
            isUsingOverage: isUsingOverage ?? base.rateLimit.isUsingOverage
        )
        // An old receipt time would dim injected windows as stale.
        var next = QuotaSnapshot(rateLimit: windows, receivedAt: setsWindows ? date : base.receivedAt)
            .with(fable: fable, receivedAt: date)
        if !clearsWindows, fiveHour == nil {
            next.fiveHourReceivedAt = base.fiveHourReceivedAt ?? (setsWindows && windows.fiveHour != nil ? base.receivedAt : nil)
        }
        if !clearsWindows, sevenDay == nil {
            next.sevenDayReceivedAt = base.sevenDayReceivedAt ?? (setsWindows && windows.sevenDay != nil ? base.receivedAt : nil)
        }
        next.credit = credit
        next.creditReceivedAt = credit == nil ? nil : date
        snapshot = next
        switch limit {
        case .unchanged:
            break
        case .allowed:
            latestOverageRejection = nil
            setRejection(nil)
        case .rejected(let rateLimitType, let resetsAt):
            latestOverageRejection = nil
            var rejected = windows
            rejected.rateLimitType = rateLimitType
            rejected.resetsAt = resetsAt
            setRejection(RejectedLimit(rejected))
        }
        now = date
        onReading?(.recorded(at: date))
    }

    /// Puts back the real readings an injection covered.
    func endInjection() {
        guard let injection else { return }
        promotion = acceptsUsageReadings ? injection.realPromotion : nil
        setRejection(injection.realRejection)
        latestOverageRejection = injection.realOverageRejection
        if let snapshot {
            self.snapshot = withoutInjection(snapshot)
        }
        self.injection = nil
        onReading?(.injectionEnded)
    }

    private func withoutInjection(_ snapshot: QuotaSnapshot) -> QuotaSnapshot {
        guard let injection else { return snapshot }
        let baseline = injection.baseline
        let windows = injection.replacesWindows ? baseline : snapshot
        var real = QuotaSnapshot(
            rateLimit: RateLimitInfo(
                fiveHour: windows?.rateLimit.fiveHour,
                sevenDay: windows?.rateLimit.sevenDay,
                isUsingOverage: injection.overridesOverage
                    ? baseline?.rateLimit.isUsingOverage ?? false
                    : snapshot.rateLimit.isUsingOverage
            ),
            receivedAt: windows?.receivedAt ?? snapshot.receivedAt,
            fiveHourReceivedAt: windows?.fiveHourReceivedAt,
            sevenDayReceivedAt: windows?.sevenDayReceivedAt
        ).with(fable: baseline?.rateLimit.fable, receivedAt: baseline?.fableReceivedAt)
        real.fableSource = baseline?.fableSource
        real.credit = baseline?.credit
        real.creditReceivedAt = baseline?.creditReceivedAt
        return real
    }
#endif

    private func persist(_ snapshot: QuotaSnapshot) {
        self.snapshot = snapshot
#if DEBUG
        let snapshot = withoutInjection(snapshot)
#endif
        if let defaults, let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Starts the once-a-minute tick that keeps the reset labels, the pacing
    /// mark and the staleness dimming current, and the focus watch that
    /// catches a return the tick would answer late. Idempotent, so every view
    /// can call it.
    func startTicking() {
        startObservingFocus()
        guard tickTimer == nil else { return }
        let timer = Timer(timeInterval: QuotaFreshness.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.now = Date() }
        }
        // A menu or a resize would otherwise hold the label back a whole minute.
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    func stopTicking() {
        tickTimer?.invalidate()
        tickTimer = nil
        stopObservingFocus()
    }

    /// Re-reads the clock when the app gains or loses focus, so a window
    /// coming back after a while shows the pacing it should rather than
    /// whatever the tick last left.
    ///
    /// The tick is suspended while the app is inactive on some setups, and it
    /// only ever fires on its own schedule — so without this, the first frame
    /// after a return can be up to a whole interval stale. Nothing re-reads
    /// below `focusRefreshInterval`, since the tick has it covered and
    /// redrawing on every app switch would be churn.
    private func startObservingFocus() {
        guard focusObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
        ]
        focusObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshIfStale() }
            }
        }
    }

    private func stopObservingFocus() {
        focusObservers.forEach(NotificationCenter.default.removeObserver)
        focusObservers = []
    }

    private func refreshIfStale() {
        let date = Date()
        guard date.timeIntervalSince(now) >= QuotaFreshness.focusRefreshInterval else { return }
        now = date
    }
}

enum QuotaPersistence {
    /// None under a test run: the test host is the Debug app, so `.standard`
    /// is the running Debug build's own defaults, and a test that feeds a
    /// session a quota would overwrite the reading it restores at launch.
    static func sharedDefaults(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isTestHost: Bool = NSClassFromString("XCTestCase") != nil
    ) -> UserDefaults? {
        environment["XCTestConfigurationFilePath"] == nil && !isTestHost ? .standard : nil
    }
}

/// A usage limit the account has hit, from a `rate_limit_event` whose
/// `status` is `rejected` while overage can't take over, or from an injected
/// `limitHit`, which always holds the account.
struct RejectedLimit: Equatable {
    /// The wire's `rateLimitType`: `five_hour` or `seven_day`, among others.
    let rateLimitType: String?
    let resetsAt: Date?

    init(rateLimitType: String?, resetsAt: Date?) {
        self.rateLimitType = rateLimitType
        self.resetsAt = resetsAt
    }

    /// An event without a top-level `resetsAt` takes the named window's.
    init(_ rateLimit: RateLimitInfo) {
        let window: RateLimitInfo.Window? = switch rateLimit.rateLimitType {
        case "five_hour": rateLimit.fiveHour
        case "seven_day": rateLimit.sevenDay
        default: nil
        }
        self.init(rateLimitType: rateLimit.rateLimitType, resetsAt: rateLimit.resetsAt ?? window?.resetsAt)
    }
}

/// Where the Fable window came from. Only `get_usage`'s goes when checking
/// usage is turned off.
enum FableSource: String, Codable {
    case stream
    /// `get_usage`; the raw value predates it and is persisted.
    case endpoint
}

struct QuotaSnapshot: Equatable, Codable {
    let rateLimit: RateLimitInfo
    /// When the newest 5h or 7d reading arrived.
    let receivedAt: Date
    /// Original reading times for windows retained or omitted by a partial update.
    var fiveHourReceivedAt: Date?
    var sevenDayReceivedAt: Date?
    /// When `rateLimit.fable` was heard, which can be later than
    /// `receivedAt`: `get_usage` reports it between turns.
    var fableReceivedAt: Date?
    var fableSource: FableSource?
    var credit: UsageCredit?
    var creditReceivedAt: Date?

    static func empty(at date: Date) -> QuotaSnapshot {
        QuotaSnapshot(rateLimit: RateLimitInfo(fiveHour: nil, sevenDay: nil, isUsingOverage: false), receivedAt: date)
    }

    func mergingWindows(fiveHour: RateLimitInfo.Window?, sevenDay: RateLimitInfo.Window?,
                        isUsingOverage: Bool, at date: Date, retainsWindows: Bool = true) -> QuotaSnapshot {
        QuotaSnapshot(
            rateLimit: RateLimitInfo(
                fiveHour: fiveHour ?? (retainsWindows ? rateLimit.fiveHour : nil),
                sevenDay: sevenDay ?? (retainsWindows ? rateLimit.sevenDay : nil),
                isUsingOverage: isUsingOverage,
                fable: rateLimit.fable
            ),
            receivedAt: date,
            fiveHourReceivedAt: fiveHour == nil ? fiveHourReceivedAt ?? (rateLimit.fiveHour == nil ? nil : receivedAt) : nil,
            sevenDayReceivedAt: sevenDay == nil ? sevenDayReceivedAt ?? (rateLimit.sevenDay == nil ? nil : receivedAt) : nil,
            fableReceivedAt: fableReceivedAt,
            fableSource: fableSource,
            credit: credit,
            creditReceivedAt: creditReceivedAt
        )
    }

    /// Whether it holds anything heard, as opposed to placeholders.
    var hasReading: Bool {
        rateLimit.fiveHour != nil || rateLimit.sevenDay != nil || rateLimit.fable != nil || credit?.usedCents != nil
    }

    var fableHeardAt: Date {
        rateLimit.fable == nil ? .distantPast : fableReceivedAt ?? receivedAt
    }

    /// The newest of the readings it holds, which is what says whether the
    /// row as a whole has gone quiet.
    var lastHeardAt: Date {
        let windowsHeardAt = rateLimit.fiveHour != nil || rateLimit.sevenDay != nil ? receivedAt : .distantPast
        let creditHeardAt = credit == nil ? .distantPast : creditReceivedAt ?? receivedAt
        let newest = max(windowsHeardAt, fableHeardAt, creditHeardAt)
        return newest == .distantPast ? receivedAt : newest
    }

    var hasEndpointReadings: Bool { credit != nil || (rateLimit.fable != nil && fableSource == .endpoint) }

    func withoutEndpointReadings() -> QuotaSnapshot {
        var next = self
        next.credit = nil
        next.creditReceivedAt = nil
        if next.fableSource == .endpoint {
            next = next.with(fable: nil, receivedAt: nil)
        }
        return next
    }

    func with(fable: RateLimitInfo.Window?, receivedAt fableDate: Date?) -> QuotaSnapshot {
        QuotaSnapshot(
            rateLimit: RateLimitInfo(
                fiveHour: rateLimit.fiveHour,
                sevenDay: rateLimit.sevenDay,
                isUsingOverage: rateLimit.isUsingOverage,
                fable: fable
            ),
            receivedAt: receivedAt,
            fiveHourReceivedAt: fiveHourReceivedAt,
            sevenDayReceivedAt: sevenDayReceivedAt,
            fableReceivedAt: fable == nil ? nil : fableDate,
            fableSource: fable == nil ? nil : fableSource,
            credit: credit,
            creditReceivedAt: creditReceivedAt
        )
    }

    /// This snapshot with `other`'s 5h and 7d windows, overage and receipt
    /// time.
    func withWindows(of other: QuotaSnapshot) -> QuotaSnapshot {
        QuotaSnapshot(
            rateLimit: RateLimitInfo(
                fiveHour: other.rateLimit.fiveHour,
                sevenDay: other.rateLimit.sevenDay,
                isUsingOverage: other.rateLimit.isUsingOverage,
                fable: rateLimit.fable
            ),
            receivedAt: other.receivedAt,
            fiveHourReceivedAt: other.fiveHourReceivedAt,
            sevenDayReceivedAt: other.sevenDayReceivedAt,
            fableReceivedAt: fableReceivedAt,
            fableSource: fableSource,
            credit: credit,
            creditReceivedAt: creditReceivedAt
        )
    }

    /// A persisted reading as it should show at launch: any window that has
    /// reset since it was saved reads 0%, with no reset time until a live
    /// reading brings one.
    func restored(now: Date) -> QuotaSnapshot {
        func restore(_ window: RateLimitInfo.Window?, length: TimeInterval, heardAt: Date) -> RateLimitInfo.Window? {
            guard let window else { return nil }
            let refilled = QuotaFreshness.hasRefilled(
                resetsAt: window.resetsAt, receivedAt: heardAt, windowLength: length, now: now
            )
            return refilled ? .init(utilization: 0, resetsAt: nil) : window
        }
        // A reading from a billing period that has ended says nothing about
        // the new one.
        let creditPeriodEnded = credit?.resetsAt.map { $0 <= now } ?? false
        let fiveHour = restore(rateLimit.fiveHour, length: QuotaWindowLength.fiveHour, heardAt: fiveHourReceivedAt ?? receivedAt)
        let sevenDay = restore(rateLimit.sevenDay, length: QuotaWindowLength.sevenDay, heardAt: sevenDayReceivedAt ?? receivedAt)
        // Overage is spent only while a window is full, so it ends with the
        // refill.
        let windowsRefilled = (fiveHour != rateLimit.fiveHour || sevenDay != rateLimit.sevenDay)
            && [fiveHour, sevenDay].allSatisfy { ($0?.utilization ?? 0) < 1 }
        return QuotaSnapshot(
            rateLimit: RateLimitInfo(
                fiveHour: fiveHour,
                sevenDay: sevenDay,
                isUsingOverage: rateLimit.isUsingOverage && !windowsRefilled,
                fable: restore(rateLimit.fable, length: QuotaWindowLength.sevenDay, heardAt: fableReceivedAt ?? receivedAt)
            ),
            receivedAt: receivedAt,
            fiveHourReceivedAt: fiveHourReceivedAt,
            sevenDayReceivedAt: sevenDayReceivedAt,
            fableReceivedAt: fableReceivedAt,
            fableSource: fableSource,
            credit: creditPeriodEnded ? nil : credit,
            creditReceivedAt: creditPeriodEnded ? nil : creditReceivedAt
        )
    }
}

/// How a quota reading ages: the tick that refreshes its labels, and the point
/// past which it is too old to present at full confidence.
///
/// Pure so the timing is testable without a view or a clock.
enum QuotaFreshness {
    static let tickInterval: TimeInterval = 60
    /// How long the clock has to have gone unread before a focus change is
    /// worth re-reading it for.
    static let focusRefreshInterval: TimeInterval = 3 * 60
    static let staleAfter: TimeInterval = 30 * 60

    /// Two missed `get_usage` polls.
    static let creditStaleAfter: TimeInterval = 2 * ClaudeUsagePollSchedule.interval

    static func isStale(receivedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(receivedAt) > staleAfter
    }

    static func isCreditStale(receivedAt: Date?, now: Date) -> Bool {
        guard let receivedAt else { return true }
        return now.timeIntervalSince(receivedAt) > creditStaleAfter
    }

    /// No credit reading is never stale: there is nothing to dim.
    static func isCreditStale(_ snapshot: QuotaSnapshot?, now: Date) -> Bool {
        snapshot?.credit != nil && isCreditStale(receivedAt: snapshot?.creditReceivedAt, now: now)
    }

    /// A live reading whose reset time has passed is not zeroed: the session
    /// is running, so the next message will report the refill, and until then
    /// the reading stands and the countdown bottoms out at `0m`. Only a
    /// reading restored at launch zeroes, through `hasRefilled`, since nothing
    /// may report for a long while.
    static func resetLabel(resetsAt: Date?, now: Date, fallback: String) -> String {
        guard let resetsAt else { return fallback }
        let seconds = max(resetsAt.timeIntervalSince(now), 0)
        if seconds >= 86400 { return "\(Int((seconds + 43200) / 86400))d" }
        if seconds >= 3600 { return "\(Int((seconds + 1800) / 3600))h" }
        return "\(Int((seconds + 30) / 60))m"
    }

    /// Whether a window has reset since it was read: its reset time has
    /// passed, or with none, a whole window length has since `receivedAt`.
    /// A window with neither is never judged refilled.
    static func hasRefilled(resetsAt: Date?, receivedAt: Date, windowLength: TimeInterval?, now: Date) -> Bool {
        if let resetsAt { return resetsAt <= now }
        guard let windowLength, windowLength > 0 else { return false }
        return receivedAt.addingTimeInterval(windowLength) <= now
    }

    /// How far through the window the clock is, 0–1, or nil when nothing says.
    ///
    /// The stream reports when a window resets but never when it opened, so
    /// the elapsed share is derived from the window's own length. Reading it
    /// against `utilization` is the point: a fill well behind the pacing mark
    /// is spending slower than the window refills, and one ahead of it is
    /// spending faster than the window will forgive.
    static func pacing(resetsAt: Date?, now: Date, window: TimeInterval) -> Double? {
        guard let resetsAt, window > 0 else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        // A reset already past says the window has refilled and no message has
        // reported it yet; claiming a full bar would overstate what is known.
        guard remaining > 0 else { return nil }
        let elapsed = window - remaining
        return Swift.min(Swift.max(elapsed / window, 0), 1)
    }

    /// The absolute time the window resets, which is what a tooltip says — the
    /// relative countdown is already the visible reading. A reset on a later
    /// day is named by weekday: only the 7d window ever spans days, and it
    /// never reaches a week out, so the day name is unambiguous and reads
    /// faster than a date. Either form carries its own "at", so it follows
    /// "Resets " directly.
    nonisolated static func absoluteResetLabel(resetsAt: Date, now: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.timeZone = timeZone
        formatter.timeStyle = .short
        guard !calendar.isDate(resetsAt, inSameDayAs: now) else {
            return "at \(formatter.string(from: resetsAt))"
        }
        let weekday = DateFormatter()
        weekday.locale = .current
        weekday.timeZone = timeZone
        weekday.setLocalizedDateFormatFromTemplate("EEEE")
        return "\(weekday.string(from: resetsAt)) at \(formatter.string(from: resetsAt))"
    }
}
