import Foundation
import Testing

@testable import Plume

@MainActor
struct QuotaReportTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let utc = TimeZone(identifier: "UTC")!

    private func report(heardAgo: TimeInterval = 180) -> QuotaReport {
        QuotaReport(
            available: true,
            heardAt: now.addingTimeInterval(-heardAgo),
            fiveHour: .init(percentUsed: 42, resetsAt: now.addingTimeInterval(2 * 3600 + 15 * 60)),
            sevenDay: .init(percentUsed: 61, resetsAt: now.addingTimeInterval(3 * 86400 + 4 * 3600)),
            isUsingOverage: false,
            credit: .init(usedCents: 1234, limitCents: 5000, remainingCents: 3766, currency: "usd", heardAt: now.addingTimeInterval(-180))
        )
    }

    @Test func textNamesWindowsResetsAndCredit() {
        let text = report().text(now: now, timeZone: utc)
        #expect(text.components(separatedBy: "\n\n").first == """
            Claude:
            5h: 42% used, resets 2027-01-15 10:15
            7d: 61% used, resets 2027-01-18 12:00
            Usage credits: $12.34 of $50.00 used, $37.66 left (heard 3m ago)
            """)
    }

    @Test func creditInAZeroDecimalCurrencyHasNoFraction() {
        var yen = report()
        yen.credit = .init(usedCents: 1500, limitCents: 20000, remainingCents: 18500, currency: "JPY")
        let line = yen.text(now: now, timeZone: utc).split(separator: "\n").first { $0.hasPrefix("Usage credits:") }
        #expect(line == "Usage credits: \u{A5}1,500 of \u{A5}20,000 used, \u{A5}18,500 left")
    }

    @Test func windowAgeComesFromTheWindowsNotTheCredit() {
        var mixed = report(heardAgo: 7200)
        mixed.heardAt = now.addingTimeInterval(-60)
        mixed.windowsHeardAt = now.addingTimeInterval(-7200)
        mixed.isStale = true
        mixed.credit?.heardAt = now.addingTimeInterval(-60)
        let text = mixed.text(now: now, timeZone: utc)
        #expect(text.contains("5h: 42% used, resets 2027-01-15 10:15, heard 2h ago (stale)"))
        #expect(text.contains("(heard 1m ago)"))
    }

    @Test func emptyReportSaysNothingWasHeard() {
        #expect(QuotaReport.empty.text(now: now).hasPrefix("Claude:\nQuota unknown (no reading)."))
    }

    @Test func staleCreditWithFreshWindows() throws {
        var snapshot = QuotaSnapshot(
            rateLimit: RateLimitInfo(fiveHour: .init(utilization: 0, resetsAt: nil), sevenDay: nil, isUsingOverage: false),
            receivedAt: now
        )
        snapshot.credit = UsageCredit(usedCents: 100, currency: "USD")
        snapshot.creditReceivedAt = now.addingTimeInterval(-3 * 3600)
        let report = QuotaReport(snapshot, now: now)
        #expect(report.isStale == false)
        #expect(report.text(now: now).contains("Usage credits: $1.00 used (heard 3h ago, stale)"))
        let json = try #require(JSONSerialization.jsonObject(with: report.jsonData(now: now)) as? [String: Any])
        let credit = try #require(json["credit"] as? [String: Any])
        #expect(credit["isStale"] as? Bool == true)
    }

    @Test func olderCreditWithoutFreshnessFlag() throws {
        let line = Data(#"{"available":true,"heardAt":0,"isUsingOverage":false,"credit":{"usedCents":100,"heardAt":0}}"#.utf8)
        let report = try CLILineCodec.decode(QuotaReport.self, from: line)
        let text = report.text(now: Date(timeIntervalSinceReferenceDate: 3 * 3600))
        #expect(text.contains("Usage credits: $1.00 used (heard 3h ago)"))
    }

    @Test func passedResetIsNotCountedDown() {
        var stale = report()
        stale.fiveHour = .init(percentUsed: 90, resetsAt: now.addingTimeInterval(-60))
        #expect(stale.text(now: now, timeZone: utc).contains("5h: 90% used, reset time has passed"))
    }

    @Test func overageAndMissingWindowsAreHandled() {
        let overage = QuotaReport(available: true, heardAt: now, sevenDay: .init(percentUsed: 100), isUsingOverage: true)
        let lines = overage.text(now: now).components(separatedBy: "\n\n").first
        #expect(lines == "Claude:\n7d: 100% used (full)\nUsing overage: yes")
    }

    @Test(arguments: [(30.0, "under a minute"), (300, "5m"), (3600, "1h"), (7500, "2h 5m"), (90000, "1d 1h"), (86400, "1d")])
    func durationUsesTwoLargestUnits(seconds: TimeInterval, expected: String) {
        #expect(QuotaReport.duration(seconds) == expected)
    }

    @Test func jsonHasIsoDatesAndOmitsAbsentValues() throws {
        let json = try #require(String(data: report().jsonData(now: now), encoding: .utf8))
        #expect(json.contains("\"heardAt\" : \"2027-01-15T07:57:00Z\""))
        #expect(json.contains("\"percentUsed\" : 42"))
        #expect(!json.contains("fable"))
    }

    @Test func textAndJSONShowTheSuggestionAndQuotaPercentages() throws {
        var report = report()
        report.fiveHour?.percentElapsed = 55
        report.sevenDay?.percentElapsed = 55
        let reset = now.addingTimeInterval(3600)
        report.codex = .init(available: true, heardAt: now, windows: [
            .init(label: "5h", percentUsed: 70, resetsAt: reset, percentElapsed: 50),
            .init(label: "Model 7d", percentUsed: 80, resetsAt: reset, percentElapsed: 60)
        ])
        report.antigravity = .init(available: true, heardAt: now, windows: [
            .init(label: "Gemini 5h", percentUsed: 3, resetsAt: reset, percentElapsed: 50)
        ])
        let data = try report.jsonData(now: now)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let suggestion = try #require(json["suggestion"] as? [String: Any])
        #expect(suggestion["provider"] as? String == "claude")
        let reason = try #require(suggestion["reason"] as? String)
        let text = report.text(now: now, timeZone: utc)
        #expect(text.hasSuffix("\n\nRecommendation: Use Claude for new work."))
        #expect(text.contains("Claude:\n5h: 42% used, 55% elapsed, resets 2027-01-15 10:15"))
        #expect(text.contains("\n7d: 61% used, 55% elapsed"))
        #expect(text.contains("Codex:\n5h: 70% used, 50% elapsed, resets 2027-01-15 09:00"))
        #expect(text.contains("\nModel 7d: 80% used, 60% elapsed"))
        #expect(text.contains("Antigravity (beta, not recommended yet):\nGemini 5h: 3% used, 50% elapsed"))
        #expect(!text.contains("Pace:"))
        #expect(!text.localizedCaseInsensitiveContains("score"))
        #expect(!text.localizedCaseInsensitiveContains("points"))
        let paces = try #require(suggestion["pace"] as? [String: [String: Any]])
        for (provider, window, used, elapsed) in [
            ("claude", "7d", 61, 55),
            ("codex", "5h", 70, 50),
            ("antigravity", "Gemini 5h", 3, 50)
        ] {
            let pace = try #require(paces[provider])
            #expect(pace["eligible"] as? Bool == (provider != "antigravity"))
            #expect(pace["status"] as? String == "known")
            #expect(pace["window"] as? String == window)
            #expect(pace["percentUsed"] as? Int == used)
            #expect(pace["percentElapsed"] as? Int == elapsed)
            #expect(pace["score"] == nil)
            #expect(pace["points"] == nil)
        }
        #expect(!reason.localizedCaseInsensitiveContains("score"))
        #expect(!reason.localizedCaseInsensitiveContains("points"))
        #expect(report.suggestion == nil)
    }

    @Test func aNearlyFullWindowCanAlsoResetSoon() throws {
        var report = report()
        report.fiveHour = .init(percentUsed: 97, resetsAt: now.addingTimeInterval(24 * 60), percentElapsed: 92)
        let text = report.text(now: now, timeZone: utc)
        #expect(text.contains("5h: 97% used (nearly full), 92% elapsed (resets soon), resets 2027-01-15 08:24"))
        let local = report.text(now: now, timeZone: try #require(TimeZone(secondsFromGMT: -8 * 3600)))
        #expect(local.contains("resets 2027-01-15 00:24"))
        let json = try #require(JSONSerialization.jsonObject(with: report.jsonData(now: now)) as? [String: Any])
        let window = try #require(json["fiveHour"] as? [String: Any])
        #expect(window["nearlyFull"] as? Bool == true)
        #expect(window["resetsSoon"] as? Bool == true)
    }

    @Test func JSONOmitsTheProviderWhenNeitherIsSuggested() throws {
        let data = try QuotaReport.empty.jsonData(now: now)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let suggestion = try #require(json["suggestion"] as? [String: Any])
        #expect(suggestion["provider"] == nil)
        let reason = try #require(suggestion["reason"] as? String)
        let text = QuotaReport.empty.text(now: now, timeZone: utc)
        #expect(text.hasSuffix("\n\nRecommendation: No recommendation. \(reason)"))
    }

    @Test func newerToolReadsClaudeOnlyReply() throws {
        let line = Data(#"{"ok":true,"quota":{"available":true,"heardAt":0,"fiveHour":{"percentUsed":0},"isUsingOverage":false}}"#.utf8)
        let report = try #require(CLILineCodec.decode(CLIResponse.self, from: line).quota)
        let text = report.text(now: Date(timeIntervalSinceReferenceDate: 0))
        #expect(text.components(separatedBy: "\n\n").first == """
            Claude:
            5h: 0% used
            """)
    }

    @Test func otherProvidersSurviveTheWireWithoutClaude() throws {
        let line = Data(#"{"ok":true,"quota":{"available":false,"isUsingOverage":false,"codex":{"available":true,"heardAt":0,"isStale":true,"windows":[{"label":"5h","percentUsed":0,"percentElapsed":50,"resetsAt":12600}]},"antigravity":{"available":false,"windows":[]}}}"#.utf8)
        let report = try #require(CLILineCodec.decode(CLIResponse.self, from: line).quota)
        let text = report.text(now: Date(timeIntervalSinceReferenceDate: 3600), timeZone: utc)
        #expect(text.contains("Codex:"))
        #expect(text.contains("5h: 0% used, 50% elapsed, resets 2001-01-01 03:30, heard 1h ago (stale)"))
        #expect(text.contains("Antigravity (beta, not recommended yet):\nQuota unknown (no reading)."))
    }

    private func sources() -> QuotaWatchSources {
        .init(claude: QuotaStore(), codex: CodexQuotaStore(), antigravity: AntigravityQuotaStore())
    }

    @Test(arguments: [true, false])
    func partialClaudePollKeepsTheRetainedWindowsAge(retainsFiveHour: Bool) {
        let store = QuotaStore()
        let old = now.addingTimeInterval(-3600)
        let window = RateLimitInfo.Window(utilization: 0.1, resetsAt: now.addingTimeInterval(3600))
        store.record(RateLimitInfo(fiveHour: window, sevenDay: window, isUsingOverage: false), at: old)
        let partial = ClaudeUsageReading(fiveHour: retainsFiveHour ? nil : window, sevenDay: retainsFiveHour ? window : nil)
        store.record(partial, at: now.addingTimeInterval(-60))
        store.record(partial, at: now)

        let report = QuotaReport(store.snapshot?.restored(now: now), now: now)
        let retained = retainsFiveHour ? report.fiveHour : report.sevenDay
        let refreshed = retainsFiveHour ? report.sevenDay : report.fiveHour
        #expect(report.windowsHeardAt == now)
        #expect(retained?.heardAt == old)
        #expect(retained?.isStale == true)
        #expect(refreshed?.heardAt == nil)
        #expect(QuotaSuggestion.evaluate(report, now: now).provider == nil)

        store.record(ClaudeUsageReading(fiveHour: window, sevenDay: window), at: now)
        let fresh = QuotaReport(store.snapshot, now: now)
        #expect(fresh.fiveHour?.heardAt == nil)
        #expect(fresh.sevenDay?.heardAt == nil)
        #expect(QuotaSuggestion.evaluate(fresh, now: now).provider == "claude")
    }

    @Test func partialClaudeStreamMarksTheWeeklyWindowUnknownUntilItReturns() {
        let store = QuotaStore()
        let weeklyDate = now.addingTimeInterval(-60)
        let week = RateLimitInfo.Window(utilization: 0.98, resetsAt: now.addingTimeInterval(86_400))
        let short = RateLimitInfo.Window(utilization: 0.01, resetsAt: now.addingTimeInterval(3600))
        store.record(RateLimitInfo(fiveHour: short, sevenDay: week, isUsingOverage: false), at: weeklyDate)
        store.record(RateLimitInfo(fiveHour: short, sevenDay: nil, isUsingOverage: false), at: now.addingTimeInterval(-20))
        store.record(RateLimitInfo(fiveHour: short, sevenDay: nil, isUsingOverage: false), at: now.addingTimeInterval(-10))
        store.record(ClaudeUsageReading(fiveHour: short), at: now)

        let report = QuotaReport(store.snapshot, now: now)
        #expect(store.snapshot?.rateLimit.sevenDay == nil)
        #expect(report.sevenDay == nil)
        #expect(report.claudeWindowMissing == true)
        #expect(QuotaSuggestion.evaluate(report, now: now).provider == nil)

        store.record(ClaudeUsageReading(sevenDay: .init(utilization: 0.2, resetsAt: week.resetsAt)), at: now)
        let fresh = QuotaReport(store.snapshot, now: now)
        #expect(fresh.claudeWindowMissing == nil)
        #expect(QuotaSuggestion.evaluate(fresh, now: now).provider == "claude")
    }

    #if DEBUG
    @Test func partialClaudeStreamTracksTheMissingRealWindowDuringInjection() {
        let store = QuotaStore()
        let weeklyDate = now.addingTimeInterval(-60)
        let week = RateLimitInfo.Window(utilization: 0.98, resetsAt: now.addingTimeInterval(86_400))
        let short = RateLimitInfo.Window(utilization: 0.01, resetsAt: now.addingTimeInterval(3600))
        store.record(RateLimitInfo(fiveHour: short, sevenDay: week, isUsingOverage: false), at: weeklyDate)
        store.inject(fable: nil, credit: nil, isUsingOverage: nil, sevenDay: short, at: now)
        store.record(RateLimitInfo(fiveHour: short, sevenDay: nil, isUsingOverage: false), at: now)

        #expect(store.snapshot?.rateLimit.sevenDay == nil)
        #expect(store.snapshot?.sevenDayReceivedAt == weeklyDate)
        store.endInjection()
        #expect(store.snapshot?.rateLimit.sevenDay == nil)
        #expect(store.snapshot?.sevenDayReceivedAt == weeklyDate)

        store.inject(fable: nil, credit: UsageCredit(usedCents: 100), isUsingOverage: nil, at: now)
        #expect(QuotaReport(store.snapshot, now: now).claudeWindowMissing == true)
        store.endInjection()
        #expect(QuotaReport(store.snapshot, now: now).claudeWindowMissing == true)
    }

    @Test func injectionOverridesAndRestoresTheRealOverageRejection() {
        let store = QuotaStore()
        let rejection = RateLimitInfo(
            fiveHour: nil, sevenDay: nil, isUsingOverage: true,
            status: .rejected, rateLimitType: "five_hour", resetsAt: now.addingTimeInterval(60)
        )
        store.record(rejection, at: now)
        store.inject(fable: nil, credit: nil, isUsingOverage: nil, limit: .allowed, at: now)
        #expect(!store.hasQuotaRejection(at: now))
        store.endInjection()
        #expect(store.hasQuotaRejection(at: now))

        store.inject(fable: nil, credit: nil, isUsingOverage: nil, limit: .allowed, at: now)
        store.record(RateLimitInfo(fiveHour: nil, sevenDay: nil, isUsingOverage: false, status: .allowed), at: now)
        store.endInjection()
        #expect(!store.hasQuotaRejection(at: now))
    }
    #endif

    @Test(arguments: [true, false])
    func claudeLimitRejectionSuppressesSuggestionUntilReset(isUsingOverage: Bool) {
        let stores = sources()
        let window = RateLimitInfo.Window(utilization: 0.1, resetsAt: now.addingTimeInterval(3600))
        stores.claude.record(RateLimitInfo(fiveHour: window, sevenDay: nil, isUsingOverage: false), at: now)
        let reset = now.addingTimeInterval(60)
        stores.claude.record(RateLimitInfo(
            fiveHour: nil, sevenDay: nil, isUsingOverage: isUsingOverage,
            status: .rejected, rateLimitType: "five_hour", resetsAt: reset
        ), at: now)
        #expect((stores.claude.rejectedLimit(at: now) == nil) == isUsingOverage)
        let blocked = QuotaReport(sources: stores, installed: [.claudeCode], readsClaudeUsage: true, now: now)
        #expect(blocked.fiveHour?.percentUsed == 10)
        #expect(blocked.claudeLimitHit == true)
        #expect(QuotaSuggestion.evaluate(blocked, now: now).provider == nil)

        let available = QuotaReport(sources: stores, installed: [.claudeCode], readsClaudeUsage: true, now: reset)
        #expect(available.claudeLimitHit == nil)
        #expect(QuotaSuggestion.evaluate(available, now: reset).provider == "claude")
    }

    @Test func freshClaudePollClearsOverageAfterTheWindowRefills() {
        let store = QuotaStore()
        let pollDate = now.addingTimeInterval(120)
        let weekReset = now.addingTimeInterval(4 * 86_400)
        let week = RateLimitInfo.Window(utilization: 0.21, resetsAt: weekReset)
        store.record(RateLimitInfo(
            fiveHour: .init(utilization: 1, resetsAt: now.addingTimeInterval(60)),
            sevenDay: week, isUsingOverage: true
        ), at: now)
        let before = QuotaReport(store.snapshot, now: now)
        #expect(before.isUsingOverage)
        #expect(QuotaSuggestion.evaluate(before, now: now).provider == nil)

        store.record(ClaudeUsageReading(
            fiveHour: .init(utilization: 0.01, resetsAt: now.addingTimeInterval(5 * 3600)),
            sevenDay: week
        ), at: pollDate)
        let after = QuotaReport(store.snapshot, now: pollDate)
        #expect(!after.isUsingOverage)
        #expect(QuotaSuggestion.evaluate(after, now: pollDate).provider == "claude")
    }

    @Test func olderToolDecodesAllClaudeFieldsFromNewReply() throws {
        struct OldResponse: Decodable {
            struct Report: Decodable {
                struct Window: Decodable {
                    let percentUsed: Int
                    let resetsAt: Date?
                }
                let available: Bool
                let heardAt, windowsHeardAt: Date?
                let fiveHour, sevenDay, fable: Window?
                let isUsingOverage: Bool
                let credit: QuotaReport.Credit?
            }
            let quota: Report
        }
        let stores = sources()
        let reset = now.addingTimeInterval(9000)
        stores.claude.record(RateLimitInfo(
            fiveHour: .init(utilization: 0, resetsAt: reset), sevenDay: nil, isUsingOverage: true
        ), at: now.addingTimeInterval(-3600))
        stores.claude.record(ClaudeUsageReading(credit: UsageCredit(usedCents: 100, limitCents: 200, currency: "USD")), at: now)
        var response = CLIResponse.success
        let report = QuotaReport(sources: stores, installed: nil, readsClaudeUsage: true, now: now)
        response.quota = report
        let old = try CLILineCodec.decode(OldResponse.self, from: CLILineCodec.encode(response).dropLast()).quota
        #expect(old.available && old.isUsingOverage)
        #expect(old.heardAt == now)
        #expect(old.windowsHeardAt == now.addingTimeInterval(-3600))
        #expect(old.fiveHour?.percentUsed == 0)
        #expect(old.fiveHour?.resetsAt == reset)
        #expect(old.sevenDay == nil && old.fable == nil)
        #expect(old.credit?.remainingCents == 100)
        let text = report.text(now: now, timeZone: utc)
        #expect(text.contains("5h: 0% used, 50% elapsed, resets 2027-01-15 10:30, heard 1h ago (stale)"))
        #expect(text.contains("Codex:\nQuota unknown (no reading)."))
        #expect(text.contains("Antigravity (beta, not recommended yet):\nQuota unknown (no reading)."))
        let filtered = QuotaReport(sources: stores, installed: [.claudeCode], readsClaudeUsage: false, now: now)
        #expect(filtered.credit == nil)
        #expect(filtered.codex == nil && filtered.antigravity == nil)
    }

    @Test func storesKeepZeroAndUnknownDurations() throws {
        let stores = sources()
        stores.codex.inject(windows: [
            .init(bucketID: "codex", bucketName: nil, slot: .primary, usedPercent: 0, durationMinutes: 60,
                  resetsAt: now.addingTimeInterval(900)),
            .init(bucketID: "codex", bucketName: nil, slot: .secondary, usedPercent: 12, durationMinutes: nil,
                  resetsAt: now.addingTimeInterval(3600))
        ], at: now.addingTimeInterval(-3600))
        stores.antigravity.record(windows: [
            .init(id: "gemini", groupName: "Gemini", bucketName: "", description: nil, windowLabel: "5h",
                  usedPercent: 0, remainingAmount: nil, durationMinutes: 300, resetsAt: nil)
        ], credits: nil, at: now)
        let report = QuotaReport(sources: stores, installed: [.codex, .antigravity], readsClaudeUsage: true, now: now)
        let text = report.text(now: now, timeZone: utc)
        #expect(!text.contains("Claude:\n"))
        #expect(text.contains("Codex:"))
        #expect(text.contains("0% used, 75% elapsed, resets 2027-01-15 08:15, heard 1h ago (stale)"))
        #expect(text.contains("Secondary: 12% used, resets 2027-01-15 09:00, heard 1h ago (stale)"))
        #expect(text.contains("Gemini 5h: 0% used"))
        let json = String(decoding: try report.jsonData(now: now), as: UTF8.self)
        #expect(json.contains("\"percentElapsed\" : 75"))
        #expect(json.contains("\"codex\""))
        #expect(json.contains("\"antigravity\""))
    }

    @Test func wireRoundTripKeepsTheReport() throws {
        var response = CLIResponse.success
        response.quota = report()
        let line = try CLILineCodec.encode(response)
        #expect(try CLILineCodec.decode(CLIResponse.self, from: line.dropLast()).quota == report())
    }

    @Test func snapshotMapsToReport() {
        let received = now.addingTimeInterval(-60)
        var snapshot = QuotaSnapshot(
            rateLimit: RateLimitInfo(
                fiveHour: .init(utilization: 0.424, resetsAt: now.addingTimeInterval(600)),
                sevenDay: nil,
                isUsingOverage: false
            ),
            receivedAt: received
        )
        snapshot.credit = UsageCredit(usedCents: 100, limitCents: 200, currency: "USD")
        snapshot.creditReceivedAt = received
        let mapped = QuotaReport(snapshot)
        #expect(mapped.available)
        #expect(mapped.heardAt == received)
        #expect(mapped.windowsHeardAt == received)
        #expect(mapped.fiveHour?.percentUsed == 42)
        #expect(mapped.sevenDay == nil)
        #expect(mapped.credit?.remainingCents == 100)
    }

    @Test func missingSnapshotMapsToEmpty() {
        #expect(QuotaReport(nil) == .empty)
        #expect(QuotaReport(QuotaSnapshot.empty(at: now)) == .empty)
    }
}
