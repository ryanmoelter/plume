import AppKit
import SwiftUI
import Testing
@testable import Plume

#if DEBUG
/// Every `injectUsage` lands the state it asks for, whatever came before it,
/// and its reply reports that state. After `settle`, the control registry
/// reads it too, in a window that was never ordered on screen.
@MainActor
struct UsageInjectionTests {
    @MainActor private struct Harness {
        let settings: AppSettings
        let store = QuotaStore()
        let poller: ClaudeUsagePoller
        let codex = CodexQuotaStore()
        let antigravity = AntigravityQuotaStore()
        let cleanup: () -> Void

        init() throws {
            let suite = "UsageInjectionTests-\(UUID().uuidString)"
            let defaults = try #require(ScratchDefaults.make(suiteName: suite))
            settings = AppSettings(defaults: defaults, domainName: suite)
            poller = ClaudeUsagePoller(store: store, settings: settings, fetch: { _ in .failed })
            cleanup = { ScratchDefaults.remove(suite) }
        }

        func inject(_ params: InjectUsageParams, now: Date = Date()) throws -> InjectUsageResult {
            try UsageInjection.apply(
                params, store: store, settings: settings, poller: poller, codex: codex, antigravity: antigravity, now: now
            )
        }
    }

    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    private func streamInfo(fiveHour: Double, status: RateLimitInfo.Status, type: String? = nil) -> RateLimitInfo {
        RateLimitInfo(
            fiveHour: .init(utilization: fiveHour, resetsAt: nil),
            sevenDay: .init(utilization: 0.1, resetsAt: nil),
            isUsingOverage: false,
            status: status,
            rateLimitType: type,
            resetsAt: status == .rejected ? now.addingTimeInterval(3600) : nil
        )
    }

    @Test func aPromotionStaysLocalToTheClaudeInjection() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let real = ClaudePromotion(startsAt: now, endsAt: now.addingTimeInterval(7200), multiplier: 3, label: "3x")
        harness.store.recordPromotion(real)
        let params = InjectUsageParams(promoMultiplier: 2, promoStartedHoursAgo: 5, promoEndsInHours: 12)
        let shown = try harness.inject(params, now: now)
        #expect(shown.promoMultiplier == 2)
        #expect(shown.promoStartsAt == now.timeIntervalSince1970 - 5 * 3600)
        #expect(shown.promoEndsAt == now.timeIntervalSince1970 + 12 * 3600)
        #expect(harness.store.lastPromotion == real)
        #expect(try harness.inject(InjectUsageParams(fiveHour: 0.2)).promoMultiplier == nil)
        #expect(try harness.inject(InjectUsageParams()).promoMultiplier == 3)
        for invalid in [
            InjectUsageParams(promoMultiplier: 2),
            InjectUsageParams(promoMultiplier: 1, promoStartedHoursAgo: 1, promoEndsInHours: 2),
            InjectUsageParams(promoMultiplier: 2, promoStartedHoursAgo: 1, promoEndsInHours: -1),
            InjectUsageParams(provider: "codex", promoMultiplier: 2, promoStartedHoursAgo: 1, promoEndsInHours: 12)
        ] {
            #expect(throws: ControlError.self) { try harness.inject(invalid) }
        }
    }

    @Test func resendingTheSameValuesKeepsThem() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let params = InjectUsageParams(fable: 0.4, creditUsed: 12, creditLimit: 50)
        let first = try harness.inject(params)
        let second = try harness.inject(params)
        #expect(first == second)
        #expect(second.fable == 0.4)
        #expect(second.creditUsed == 12)
        #expect(second.shows == ["fable", "credit"])
    }

    @Test func aBareInjectPutsTheRealReadingsBackAndResumesPolling() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        harness.settings.readsClaudeUsage = true
        harness.store.record(ClaudeUsageReading(fable: RateLimitInfo.Window(utilization: 0.2, resetsAt: nil)), at: Date())
        _ = try harness.inject(InjectUsageParams(fable: 0.4, creditUsed: 12, creditLimit: 50))
        #expect(harness.poller.isSuspended)

        let cleared = try harness.inject(InjectUsageParams())
        #expect(cleared.fable == 0.2)
        #expect(cleared.creditUsed == nil)
        #expect(cleared.shows == ["fable"])
        #expect(!harness.poller.isSuspended)
        #expect(harness.poller.status == .checking)
    }

    @Test func aBareInjectWithoutAnInjectionLeavesThePollAlone() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        harness.settings.readsClaudeUsage = true
        _ = try harness.inject(InjectUsageParams())
        #expect(harness.poller.status == .idle)
    }

    @Test func endingAnInjectionChecksOnlyWhereTheReplyWouldShow() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        harness.settings.readsClaudeUsage = true
        let unlimited = UsageCredit(usedCents: 100, limitCents: nil, balanceCents: nil, isEnabled: true, currency: "USD")
        harness.store.record(ClaudeUsageReading(credit: unlimited), at: Date())
        _ = try harness.inject(InjectUsageParams(fable: 0.4))
        _ = try harness.inject(InjectUsageParams())
        #expect(harness.poller.status == .idle)

        let limited = UsageCredit(usedCents: 100, limitCents: 500, balanceCents: nil, isEnabled: true, currency: "USD")
        harness.store.record(ClaudeUsageReading(credit: limited), at: Date())
        _ = try harness.inject(InjectUsageParams(fable: 0.4))
        _ = try harness.inject(InjectUsageParams())
        #expect(harness.poller.status == .checking)
    }

    @Test func injectsTheWindowsAndALimitThatResetsInSeconds() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let result = try harness.inject(
            InjectUsageParams(
                fiveHour: 1, fiveHourResetsInHours: 2, sevenDay: 0.6, limitHit: "five_hour", limitResetsInMinutes: 0.5
            ),
            now: now
        )
        #expect(result.fiveHour == 1)
        #expect(result.fiveHourResetsAt == now.timeIntervalSince1970 + 7200)
        #expect(result.sevenDay == 0.6)
        #expect(result.sevenDayResetsAt == nil)
        #expect(result.hasWindows)
        #expect(result.limitHit == "five_hour")
        #expect(result.limitResetsAt == now.timeIntervalSince1970 + 30)
        #expect(harness.poller.isSuspended)
        #expect(harness.store.rejectedLimit(at: now.addingTimeInterval(29)) != nil)
        #expect(harness.store.rejectedLimit(at: now.addingTimeInterval(30)) == nil)
    }

    @Test func aLimitWithoutItsOwnResetTakesItsWindows() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let result = try harness.inject(
            InjectUsageParams(sevenDay: 1, sevenDayResetsInHours: 30, limitHit: "seven_day"), now: now
        )
        #expect(result.limitHit == "seven_day")
        #expect(result.limitResetsAt == now.timeIntervalSince1970 + 30 * 3600)
    }

    @Test func aBareInjectPutsTheRealWindowsAndLimitBack() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        harness.store.record(streamInfo(fiveHour: 0.2, status: .rejected, type: "five_hour"), at: now)
        let lifted = try harness.inject(InjectUsageParams(fiveHour: 0.9, limitHit: "none"), now: now)
        #expect(lifted.fiveHour == 0.9)
        #expect(lifted.limitHit == nil)

        let restored = try harness.inject(InjectUsageParams(), now: now)
        #expect(restored.fiveHour == 0.2)
        #expect(restored.sevenDay == 0.1)
        #expect(restored.limitHit == "five_hour")
        #expect(!harness.poller.isSuspended)
    }

    /// A stream reading is real, so it replaces injected windows and limit,
    /// and ending the injection keeps it.
    @Test func aStreamReadingReplacesInjectedWindowsAndLimit() throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        _ = try harness.inject(InjectUsageParams(fiveHour: 1, limitHit: "five_hour", limitResetsInMinutes: 5), now: now)
        harness.store.record(streamInfo(fiveHour: 0.3, status: .allowed), at: now.addingTimeInterval(1))
        #expect(harness.store.snapshot?.rateLimit.fiveHour?.utilization == 0.3)
        #expect(harness.store.rejectedLimit == nil)

        let restored = try harness.inject(InjectUsageParams(), now: now.addingTimeInterval(2))
        #expect(restored.fiveHour == 0.3)
        #expect(restored.limitHit == nil)
    }

    @Test func injectedWindowsNeverReachDisk() throws {
        let suite = "UsageInjectionTests-\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        defer { ScratchDefaults.remove(suite) }
        let store = QuotaStore(defaults: defaults)
        store.record(streamInfo(fiveHour: 0.2, status: .allowed), at: now)

        store.inject(
            fable: nil, credit: nil, isUsingOverage: nil, fiveHour: .init(utilization: 0.9, resetsAt: nil), at: now
        )
        store.forgetEndpointReadings()

        let saved = try #require(defaults.data(forKey: QuotaStore.defaultsKey))
        let persisted = try JSONDecoder().decode(QuotaSnapshot.self, from: saved)
        #expect(persisted.rateLimit.fiveHour?.utilization == 0.2)
    }

    @Test(.hangGuard) func theRegistryReadsAnInjectionOnceSettled() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 240, height: 60), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: SidebarQuotaRow(quota: harness.store, settings: harness.settings, poller: harness.poller).frame(width: 240)
        )
        defer { window.close() }
        await UsageInjection.settle([window])
        let fable = {
            ControlRegistry.shared.entries(id: AccessibilityID.sidebarQuotaFable)
                .filter { $0.entry.window === window }
                .map { $0.entry.value ?? "" }
        }
        #expect(fable() == [])

        // The first inserts the glyph; the others change it in place.
        for (utilization, expected) in [(0.4, "40%"), (0.4, "40%"), (0.6, "60%")] {
            _ = try harness.inject(InjectUsageParams(fable: utilization))
            // SwiftUI can defer the row's update past one settle while a full
            // run holds the main thread.
            repeat {
                await UsageInjection.settle([window])
            } while fable() != [expected] && !Task.isCancelled
            #expect(fable() == [expected])
        }
    }
}
#endif
