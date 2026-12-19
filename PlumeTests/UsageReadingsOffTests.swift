import Foundation
import Testing
@testable import Plume

/// With checking usage off, credit and Fable are deleted and never shown
/// (PLUME-686); the 5h and 7d windows stay.
@MainActor
struct UsageReadingsOffTests {
    private let start = Date(timeIntervalSince1970: 1_795_000_000)

    private func window(_ utilization: Double) -> RateLimitInfo.Window {
        .init(utilization: utilization, resetsAt: nil)
    }

    private func streamInfo(fable: Double?) -> RateLimitInfo {
        RateLimitInfo(fiveHour: window(0.1), sevenDay: window(0.5), isUsingOverage: false, fable: fable.map { window($0) })
    }

    private func scratchDefaults() throws -> (UserDefaults, () -> Void) {
        let suite = "UsageReadingsOffTests-\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        return (defaults, { ScratchDefaults.remove(suite) })
    }

    private func persisted(_ defaults: UserDefaults) throws -> QuotaSnapshot {
        let data = try #require(defaults.data(forKey: QuotaStore.defaultsKey))
        return try JSONDecoder().decode(QuotaSnapshot.self, from: data)
    }

    private func seed(_ store: QuotaStore) {
        store.record(streamInfo(fable: 0.4), at: start)
        store.record(
            ClaudeUsageReading(fable: window(0.3), credit: UsageCredit(usedCents: 700, limitCents: 5000)), at: start
        )
    }

    @Test func turningOffDeletesCreditAndBothFableSourcesInMemoryAndOnDisk() throws {
        let (defaults, cleanup) = try scratchDefaults()
        defer { cleanup() }
        let store = QuotaStore(defaults: defaults, now: start)
        seed(store)
        #expect(store.snapshot?.credit != nil)

        store.setAcceptsUsageReadings(false)
        for snapshot in [try #require(store.snapshot), try persisted(defaults)] {
            #expect(snapshot.credit == nil)
            #expect(snapshot.creditReceivedAt == nil)
            #expect(snapshot.rateLimit.fable == nil)
            #expect(snapshot.rateLimit.fiveHour?.utilization == 0.1)
            #expect(snapshot.rateLimit.sevenDay?.utilization == 0.5)
        }
    }

    @Test func pollerToggleOffClearsTheStore() throws {
        let (defaults, cleanup) = try scratchDefaults()
        defer { cleanup() }
        let settings = AppSettings(defaults: defaults, domainName: "UsageReadingsOffTests")
        settings.readsClaudeUsage = true
        let store = QuotaStore(now: start)
        seed(store)
        let poller = ClaudeUsagePoller(store: store, settings: settings, fetch: { _ in .unavailable }, canPoll: false)
        poller.setEnabled(false)
        #expect(store.snapshot?.credit == nil)
        #expect(store.snapshot?.rateLimit.fable == nil)
        #expect(!store.acceptsUsageReadings)
    }

    @Test func aLaunchWithCheckingOffLoadsAndRewritesNoStaleReading() throws {
        let (defaults, cleanup) = try scratchDefaults()
        defer { cleanup() }
        seed(QuotaStore(defaults: defaults, now: start))
        #expect(try persisted(defaults).credit != nil)

        let relaunched = QuotaStore(defaults: defaults, now: start, acceptsUsageReadings: false)
        #expect(relaunched.snapshot?.credit == nil)
        #expect(relaunched.snapshot?.rateLimit.fable == nil)
        #expect(relaunched.snapshot?.rateLimit.fiveHour?.utilization == 0.1)
        let onDisk = try persisted(defaults)
        #expect(onDisk.credit == nil)
        #expect(onDisk.rateLimit.fable == nil)
    }

    @Test func whileOffNeitherTheStreamNorTheEndpointRecordsThem() {
        let store = QuotaStore(now: start, acceptsUsageReadings: false)
        store.record(streamInfo(fable: 0.4), at: start)
        store.record(
            ClaudeUsageReading(fable: window(0.3), credit: UsageCredit(usedCents: 700, limitCents: 5000)), at: start
        )
        #expect(store.snapshot?.rateLimit.fable == nil)
        #expect(store.snapshot?.credit == nil)
        #expect(store.snapshot?.rateLimit.fiveHour?.utilization == 0.1)
    }

    @Test func turningBackOnRecordsAgain() {
        let store = QuotaStore(now: start, acceptsUsageReadings: false)
        store.setAcceptsUsageReadings(true)
        store.record(streamInfo(fable: 0.4), at: start)
        #expect(store.snapshot?.rateLimit.fable?.utilization == 0.4)
    }

    @Test func extrasShowNothingWhileOffEvenWhenAlwaysShown() {
        var snapshot = QuotaSnapshot.empty(at: start).with(fable: window(0.5), receivedAt: start)
        snapshot.credit = UsageCredit(usedCents: 1240, limitCents: 5000)
        let off = SidebarQuotaExtras(snapshot: snapshot, alwaysShows: true, readsUsage: false, now: start)
        #expect(!off.showsFable && !off.showsCredit)
        let on = SidebarQuotaExtras(snapshot: snapshot, alwaysShows: true, readsUsage: true, now: start)
        #expect(on.showsFable && on.showsCredit)
    }

    @Test func aDriverInjectionStillLandsWhileOff() {
        let store = QuotaStore(now: start, acceptsUsageReadings: false)
        store.inject(fable: window(0.4), credit: UsageCredit(usedCents: 1240, limitCents: 5000), isUsingOverage: nil)
        #expect(store.snapshot?.rateLimit.fable?.utilization == 0.4)
        #expect(store.snapshot?.credit?.usedCents == 1240)
    }
}
