import Foundation
import Testing
@testable import Plume

/// Quota is shared across chats, kept at its last known reading past the reset
/// cutoff, and dimmed once it is old — the three behaviors PLUME-117 adds.
@MainActor
struct QuotaStoreTests {
    private func info(fiveHour: Double?, sevenDay: Double? = nil, resetsAt: Date? = nil) -> RateLimitInfo {
        RateLimitInfo(
            fiveHour: fiveHour.map { .init(utilization: $0, resetsAt: resetsAt) },
            sevenDay: sevenDay.map { .init(utilization: $0, resetsAt: resetsAt) },
            isUsingOverage: false
        )
    }

    @Test func recordsTheLatestReading() {
        let store = QuotaStore()
        let now = Date()
        store.record(info(fiveHour: 0.2), at: now)
        store.record(info(fiveHour: 0.45), at: now.addingTimeInterval(60))

        #expect(store.snapshot?.rateLimit.fiveHour?.utilization == 0.45)
        #expect(store.snapshot?.receivedAt == now.addingTimeInterval(60))
    }

    @Test func aPollUpdatesStaleWindows() {
        let store = QuotaStore()
        let now = Date()
        store.record(info(fiveHour: 0, sevenDay: 0.78), at: now.addingTimeInterval(-86400))
        let usage = ClaudeUsageReading(
            fiveHour: .init(utilization: 0.42, resetsAt: nil), sevenDay: .init(utilization: 0.878, resetsAt: nil)
        )
        store.record(usage, at: now)

        #expect(store.snapshot?.rateLimit.fiveHour?.utilization == 0.42)
        #expect(store.snapshot?.rateLimit.sevenDay?.utilization == 0.878)
        #expect(store.snapshot?.receivedAt == now)
    }

    @Test func aNewerStreamReadingSurvivesAnOlderPoll() {
        let store = QuotaStore()
        let now = Date()
        store.record(info(fiveHour: 0.5), at: now)
        store.record(ClaudeUsageReading(fiveHour: .init(utilization: 0.1, resetsAt: nil)), at: now.addingTimeInterval(-30))

        #expect(store.snapshot?.rateLimit.fiveHour?.utilization == 0.5)
        #expect(store.snapshot?.receivedAt == now)
    }

    @Test func keepsTheLastReadingWhenAPayloadCarriesNoWindows() {
        let store = QuotaStore()
        store.record(info(fiveHour: 0.45))
        store.record(info(fiveHour: nil))

        #expect(store.snapshot?.rateLimit.fiveHour?.utilization == 0.45)
    }

    @Test func staleOnlyPastTheThreshold() {
        let received = Date()
        #expect(!QuotaFreshness.isStale(receivedAt: received, now: received.addingTimeInterval(29 * 60)))
        #expect(QuotaFreshness.isStale(receivedAt: received, now: received.addingTimeInterval(31 * 60)))
    }

    @Test func countdownBottomsOutRatherThanZeroingTheQuota() {
        let now = Date()
        let label = QuotaFreshness.resetLabel(
            resetsAt: now.addingTimeInterval(-600),
            now: now,
            fallback: "5h"
        )

        #expect(label == "0m")
    }

    @Test func countdownUnits() {
        let now = Date()
        #expect(QuotaFreshness.resetLabel(resetsAt: now.addingTimeInterval(45 * 60), now: now, fallback: "5h") == "45m")
        #expect(QuotaFreshness.resetLabel(resetsAt: now.addingTimeInterval(2 * 3600), now: now, fallback: "5h") == "2h")
        #expect(QuotaFreshness.resetLabel(resetsAt: now.addingTimeInterval(3 * 86400), now: now, fallback: "7d") == "3d")
        #expect(QuotaFreshness.resetLabel(resetsAt: nil, now: now, fallback: "7d") == "7d")
    }

    /// The tooltip says when the window resets, so a same-day reset is a bare
    /// time and a later one names its weekday.
    @Test func absoluteLabelNamesTheWeekdayOnlyWhenItIsNotToday() {
        var components = DateComponents()
        components.year = 2026
        components.month = 3
        components.day = 4
        components.hour = 9
        let calendar = Calendar.current
        let now = calendar.date(from: components)!
        let sameDay = now.addingTimeInterval(4 * 3600)
        let nextDay = now.addingTimeInterval(30 * 3600)

        let sameDayLabel = QuotaFreshness.absoluteResetLabel(resetsAt: sameDay, now: now)
        let nextDayLabel = QuotaFreshness.absoluteResetLabel(resetsAt: nextDay, now: now)

        // 4 March 2026 is a Wednesday, so a reset 30h later lands on Thursday.
        let thursday = DateFormatter()
        thursday.locale = .current
        thursday.setLocalizedDateFormatFromTemplate("EEEE")
        let expected = thursday.string(from: nextDay)

        #expect(sameDayLabel.hasPrefix("at "))
        #expect(!sameDayLabel.contains(expected))
        #expect(nextDayLabel.contains(expected))
        #expect(!nextDayLabel.contains("/"))
    }

    /// The decoder's own quota path is what feeds the store, so a wire line
    /// round-trips into it at the 0–1 scale the stream uses.
    @Test func decodedRateLimitReachesTheStoreUnscaled() throws {
        let line = """
        {"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":false,\
        "unifiedWindows":{"five_hour":{"utilization":0.28,"resetsAt":1788341400},\
        "seven_day":{"utilization":0.1,"resetsAt":1788663600}}}}
        """
        let message = try #require(StreamJSONDecoder.decode(line: line))
        guard case .rateLimit(let info) = message else {
            Issue.record("expected a rate limit message")
            return
        }

        let store = QuotaStore()
        store.record(info)

        #expect(store.snapshot?.rateLimit.fiveHour?.utilization == 0.28)
        #expect(store.snapshot?.rateLimit.sevenDay?.utilization == 0.1)
    }
}

/// How far through a quota window the clock is, which the pacing band draws.
/// The stream reports only when a window resets, so the elapsed share comes
/// from the window's own length.
@MainActor
struct QuotaPacingTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    /// An hour left of five means four are gone: 80% through.
    @Test func anHourLeftOfFiveIsEightyPercent() throws {
        let pacing = try #require(QuotaFreshness.pacing(
            resetsAt: now.addingTimeInterval(3600),
            now: now,
            window: QuotaWindowLength.fiveHour
        ))
        #expect(abs(pacing - 0.8) < 0.0001)
    }

    @Test func aFullWindowRemainingIsTheStart() throws {
        let pacing = try #require(QuotaFreshness.pacing(
            resetsAt: now.addingTimeInterval(QuotaWindowLength.fiveHour),
            now: now,
            window: QuotaWindowLength.fiveHour
        ))
        #expect(abs(pacing) < 0.0001)
    }

    /// A reset further out than the window's length would read as negative
    /// elapsed; the band clamps rather than drawing backwards.
    @Test func aResetBeyondTheWindowClampsToTheStart() throws {
        let pacing = try #require(QuotaFreshness.pacing(
            resetsAt: now.addingTimeInterval(QuotaWindowLength.fiveHour * 2),
            now: now,
            window: QuotaWindowLength.fiveHour
        ))
        #expect(pacing == 0)
    }

    /// A reset already past means the window refilled and no message has said
    /// so yet. Drawing a full band would overstate what is known.
    @Test func aPassedResetPacesNothing() {
        #expect(QuotaFreshness.pacing(
            resetsAt: now.addingTimeInterval(-60),
            now: now,
            window: QuotaWindowLength.fiveHour
        ) == nil)
    }

    @Test func noResetTimePacesNothing() {
        #expect(QuotaFreshness.pacing(
            resetsAt: nil,
            now: now,
            window: QuotaWindowLength.fiveHour
        ) == nil)
    }

    @Test func halfOfTheSevenDayWindow() throws {
        let pacing = try #require(QuotaFreshness.pacing(
            resetsAt: now.addingTimeInterval(QuotaWindowLength.sevenDay / 2),
            now: now,
            window: QuotaWindowLength.sevenDay
        ))
        #expect(abs(pacing - 0.5) < 0.0001)
    }
}

/// A focus change re-reads the clock, but only once it has gone unread long
/// enough to be worth a redraw.
@MainActor
struct QuotaFocusRefreshTests {
    @Test func theThresholdSitsBetweenTheTickAndStaleness() {
        // The tick keeps things current under a minute, so the focus refresh
        // exists for gaps longer than that but well short of stale.
        #expect(QuotaFreshness.focusRefreshInterval > QuotaFreshness.tickInterval)
        #expect(QuotaFreshness.focusRefreshInterval < QuotaFreshness.staleAfter)
    }

    /// `record` advances the clock, so a reading that just arrived is not
    /// stale and the bars draw at full strength.
    @Test func aFreshReadingIsNotStale() {
        let now = Date()
        let store = QuotaStore(now: now.addingTimeInterval(-2 * QuotaFreshness.staleAfter))
        store.record(
            RateLimitInfo(
                fiveHour: .init(utilization: 0.5, resetsAt: now.addingTimeInterval(3600)),
                sevenDay: nil,
                isUsingOverage: false
            ),
            at: now
        )

        let snapshot = store.snapshot
        #expect(snapshot != nil)
        #expect(store.now == now)
        #expect(!QuotaFreshness.isStale(receivedAt: snapshot!.receivedAt, now: store.now))
    }

    /// Ticking the clock past the threshold makes the same reading stale
    /// without a new payload — which is what dims the fill and the text.
    @Test func timePassingAloneTurnsAReadingStale() {
        let received = Date()
        let later = received.addingTimeInterval(QuotaFreshness.staleAfter + 1)

        #expect(QuotaFreshness.isStale(receivedAt: received, now: later))
    }
}

/// Where the pacing mark sits and how wide it draws.
@MainActor
struct PacingMarkLayoutTests {
    private let barWidth: CGFloat = 100

    /// The dot sits at its true position on either side of the fill: the two
    /// layers, not the offset, are what keep it legible against the fill.
    @Test func theOffsetIsTheSameOnEitherSideOfTheFill() {
        let behind = PacingMark.offset(pacing: 0.8, barWidth: barWidth)
        let ahead = PacingMark.offset(pacing: 0.8, barWidth: barWidth)
        #expect(behind == ahead)
    }

    @Test func theDotIsCenteredOnThePacingFraction() {
        for pacing in [0.02, 0.5, 0.99, 1.0] {
            let center = PacingMark.offset(pacing: pacing, barWidth: barWidth) + PacingMark.width / 2
            #expect(abs(center - barWidth * pacing) < 0.0001)
        }
    }

    /// Centering is kept at the ends rather than traded for a whole dot, so
    /// a full window clips the trailing half instead of pulling it inward.
    @Test func aFullWindowOverhangsTheTrailingEnd() {
        #expect(PacingMark.offset(pacing: 1, barWidth: barWidth) == barWidth - PacingMark.width / 2)
    }
}

/// A `rejected` `rate_limit_event` holds the account at a limit, unless
/// overage can take over, until a later event says `allowed` or the limit's
/// reset passes. Nothing about it reaches
/// disk.
@MainActor
struct QuotaRejectedLimitTests {
    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    /// Captured from Claude Code 2.1.340.
    private let allowedLine = """
    {"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1797335400,"rateLimitType":"five_hour",\
    "overageStatus":"allowed","overageResetsAt":1798761600,"isUsingOverage":false,\
    "unifiedWindows":{"five_hour":{"utilization":0.21,"resetsAt":1797335400,"status":"allowed"},\
    "seven_day":{"utilization":0.02,"resetsAt":1797735600,"status":"allowed"}}}}
    """

    private func decode(_ line: String) throws -> RateLimitInfo {
        var info: RateLimitInfo?
        if case .rateLimit(let decoded)? = StreamJSONDecoder.decode(line: line) { info = decoded }
        return try #require(info)
    }

    private func info(
        _ status: RateLimitInfo.Status?, type: String? = "five_hour", resetsAt: Date? = nil, fiveHourResetsAt: Date? = nil
    ) -> RateLimitInfo {
        RateLimitInfo(
            fiveHour: .init(utilization: 1, resetsAt: fiveHourResetsAt),
            sevenDay: .init(utilization: 0.4, resetsAt: nil),
            isUsingOverage: false,
            status: status,
            rateLimitType: type,
            resetsAt: resetsAt
        )
    }

    @Test func decodesTheLimitState() throws {
        let info = try decode(allowedLine)
        #expect(info.status == .allowed)
        #expect(info.rateLimitType == "five_hour")
        #expect(info.resetsAt == Date(timeIntervalSince1970: 1_797_335_400))
        #expect(info.fiveHour == .init(utilization: 0.21, resetsAt: Date(timeIntervalSince1970: 1_797_335_400)))

        let rejected = try decode(allowedLine.replacingOccurrences(of: #"{"status":"allowed""#, with: #"{"status":"rejected""#))
        #expect(rejected.status == .rejected)
        let warning = try decode(allowedLine.replacingOccurrences(of: #"{"status":"allowed""#, with: #"{"status":"allowed_warning""#))
        #expect(warning.status == .allowedWarning)
    }

    @Test func aPayloadWithoutTheLimitStateStillDecodes() throws {
        let info = try decode("""
        {"type":"rate_limit_event","rate_limit_info":{"isUsingOverage":false,\
        "unifiedWindows":{"five_hour":{"utilization":0.28,"resetsAt":1788341400}}}}
        """)
        #expect(info.status == nil)
        #expect(info.rateLimitType == nil)
        #expect(info.resetsAt == nil)
        #expect(info.fiveHour?.utilization == 0.28)
    }

    /// A snapshot saved before the limit state existed has none of its keys.
    @Test func aSnapshotStoredBeforeTheLimitStateStillDecodes() throws {
        let stored = #"{"rateLimit":{"fiveHour":{"utilization":0.3},"isUsingOverage":false},"receivedAt":0}"#
        let snapshot = try JSONDecoder().decode(QuotaSnapshot.self, from: Data(stored.utf8))
        #expect(snapshot.rateLimit.fiveHour?.utilization == 0.3)
        #expect(snapshot.rateLimit.status == nil)
    }

    @Test func aRejectionHoldsUntilAnAllowedEvent() {
        let store = QuotaStore(now: now)
        let reset = now.addingTimeInterval(600)
        store.record(info(.rejected, resetsAt: reset), at: now)
        #expect(store.rejectedLimit == RejectedLimit(rateLimitType: "five_hour", resetsAt: reset))

        store.record(info(nil), at: now.addingTimeInterval(10))
        #expect(store.rejectedLimit != nil)

        store.record(info(.allowedWarning), at: now.addingTimeInterval(20))
        #expect(store.rejectedLimit == nil)
    }

    @Test func aRejectionEndsWhenItsResetPasses() {
        let store = QuotaStore(now: now)
        let reset = now.addingTimeInterval(90)
        store.record(info(.rejected, resetsAt: reset), at: now)
        #expect(store.rejectedLimit(at: reset.addingTimeInterval(-1)) != nil)
        #expect(store.rejectedLimit(at: reset) == nil)
    }

    @Test func aRejectionWithoutItsOwnResetTakesItsWindows() {
        let store = QuotaStore(now: now)
        let windowReset = now.addingTimeInterval(3600)
        store.record(info(.rejected, fiveHourResetsAt: windowReset), at: now)
        #expect(store.rejectedLimit?.resetsAt == windowReset)
    }

    /// Captured from Claude Code 2.1.340 while the session kept working on
    /// extra usage.
    private let rejectedOnOverageLine = """
    {"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1797353400,"rateLimitType":"five_hour","overageStatus":"allowed","overageResetsAt":1798761600,"isUsingOverage":true,"overageInUse":true,"unifiedWindows":{"five_hour":{"utilization":1.01,"resetsAt":1797353400,"status":"rejected","surpassedThreshold":1},"seven_day":{"utilization":0.21,"resetsAt":1797735600,"status":"allowed"}}}}
    """

    @Test func aRejectedWindowOnOverageHoldsNothing() throws {
        let overage = try decode(rejectedOnOverageLine)
        #expect(overage.status == .rejected)
        #expect(overage.overageStatus == "allowed")
        #expect(!overage.isBlocked)

        let store = QuotaStore(now: now)
        store.record(info(.rejected, resetsAt: now.addingTimeInterval(600)), at: now)
        store.record(overage, at: now.addingTimeInterval(10))
        #expect(store.rejectedLimit == nil)

        let limitText = TurnResult(
            subtype: "error_during_execution",
            isError: true,
            text: "You've hit your limit",
            totalCostUSD: nil,
            contextWindow: nil,
            inputTokens: nil,
            cacheReadInputTokens: nil,
            cacheCreationInputTokens: nil,
            outputTokens: nil
        )
        #expect(TurnRecoveryReason.classify(limitText, wasInterrupted: false, rejectedLimit: store.rejectedLimit) == nil)
    }

    @Test func aRejectionBlocksOnlyWhenOverageCannotTakeOver() {
        var rejected = info(.rejected)
        #expect(rejected.isBlocked)
        rejected.overageStatus = "rejected"
        #expect(rejected.isBlocked)
        rejected.overageStatus = "allowed"
        #expect(!rejected.isBlocked)
    }

    @Test func aRejectionNeverReachesDisk() throws {
        let suite = "QuotaRejectedLimitTests-\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        defer { ScratchDefaults.remove(suite) }
        QuotaStore(defaults: defaults, now: now).record(info(.rejected, resetsAt: now.addingTimeInterval(600)), at: now)

        let relaunched = QuotaStore(defaults: defaults, now: now)
        #expect(relaunched.snapshot?.rateLimit.fiveHour?.utilization == 1)
        #expect(relaunched.snapshot?.rateLimit.status == nil)
        #expect(relaunched.rejectedLimit == nil)
    }
}
