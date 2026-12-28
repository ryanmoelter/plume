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
        #expect(text == """
            Claude quota, windows last heard 3m ago
            5h: 42% used, resets in 2h 15m (Fri 10:15 AM)
            7d: 61% used, resets in 3d 4h (Mon 12:00 PM)
            Usage credits: $12.34 of $50.00 used, $37.66 left (heard 3m ago)
            """)
    }

    @Test func creditInAZeroDecimalCurrencyHasNoFraction() {
        var yen = report()
        yen.credit = .init(usedCents: 1500, limitCents: 20000, remainingCents: 18500, currency: "JPY")
        let line = yen.text(now: now, timeZone: utc).split(separator: "\n").last.map(String.init)
        #expect(line == "Usage credits: \u{A5}1,500 of \u{A5}20,000 used, \u{A5}18,500 left")
    }

    @Test func windowAgeComesFromTheWindowsNotTheCredit() {
        var mixed = report(heardAgo: 7200)
        mixed.heardAt = now.addingTimeInterval(-60)
        mixed.windowsHeardAt = now.addingTimeInterval(-7200)
        mixed.credit?.heardAt = now.addingTimeInterval(-60)
        let text = mixed.text(now: now, timeZone: utc)
        #expect(text.hasPrefix("Claude quota, windows last heard 2h ago"))
        #expect(text.contains("(heard 1m ago)"))
    }

    @Test func emptyReportSaysNothingWasHeard() {
        #expect(QuotaReport.empty.text(now: now).hasPrefix("No Claude quota reading yet"))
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
        #expect(report.text(now: now).hasSuffix("Usage credits: $1.00 used (heard 3h ago, stale)"))
        let json = try #require(JSONSerialization.jsonObject(with: report.jsonData()) as? [String: Any])
        let credit = try #require(json["credit"] as? [String: Any])
        #expect(credit["isStale"] as? Bool == true)
    }

    @Test func olderCreditWithoutFreshnessFlag() throws {
        let line = Data(#"{"available":true,"heardAt":0,"isUsingOverage":false,"credit":{"usedCents":100,"heardAt":0}}"#.utf8)
        let report = try CLILineCodec.decode(QuotaReport.self, from: line)
        let text = report.text(now: Date(timeIntervalSinceReferenceDate: 3 * 3600))
        #expect(text.hasSuffix("Usage credits: $1.00 used (heard 3h ago)"))
    }

    @Test func passedResetIsNotCountedDown() {
        var stale = report()
        stale.fiveHour = .init(percentUsed: 90, resetsAt: now.addingTimeInterval(-60))
        #expect(stale.text(now: now, timeZone: utc).contains("5h: 90% used, reset time has passed"))
    }

    @Test func overageAndMissingWindowsAreHandled() {
        let overage = QuotaReport(available: true, heardAt: now, sevenDay: .init(percentUsed: 100), isUsingOverage: true)
        let lines = overage.text(now: now).split(separator: "\n")
        #expect(lines == ["Claude quota, windows last heard under a minute ago", "7d: 100% used", "Using overage: yes"])
    }

    @Test(arguments: [(30.0, "under a minute"), (300, "5m"), (3600, "1h"), (7500, "2h 5m"), (90000, "1d 1h"), (86400, "1d")])
    func durationUsesTwoLargestUnits(seconds: TimeInterval, expected: String) {
        #expect(QuotaReport.duration(seconds) == expected)
    }

    @Test func jsonHasIsoDatesAndOmitsAbsentValues() throws {
        let json = try #require(String(data: report().jsonData(), encoding: .utf8))
        #expect(json.contains("\"heardAt\" : \"2027-01-15T07:57:00Z\""))
        #expect(json.contains("\"percentUsed\" : 42"))
        #expect(!json.contains("fable"))
    }

    @Test func newerToolReadsClaudeOnlyReply() throws {
        let line = Data(#"{"ok":true,"quota":{"available":true,"heardAt":0,"fiveHour":{"percentUsed":0},"isUsingOverage":false}}"#.utf8)
        let report = try #require(CLILineCodec.decode(CLIResponse.self, from: line).quota)
        #expect(report.text(now: Date(timeIntervalSinceReferenceDate: 0)) == """
            Claude quota, windows last heard under a minute ago
            5h: 0% used
            """)
    }

    @Test func otherProvidersSurviveTheWireWithoutClaude() throws {
        let line = Data(#"{"ok":true,"quota":{"available":false,"isUsingOverage":false,"codex":{"available":true,"heardAt":0,"isStale":true,"windows":[{"label":"5h","percentUsed":0,"percentElapsed":50,"resetsAt":12600}]},"antigravity":{"available":false,"windows":[]}}}"#.utf8)
        let report = try #require(CLILineCodec.decode(CLIResponse.self, from: line).quota)
        let text = report.text(now: Date(timeIntervalSinceReferenceDate: 3600), timeZone: utc)
        #expect(text.contains("Codex quota, last heard 1h ago (stale)"))
        #expect(text.contains("5h: 0% used, 50% elapsed, resets in 2h 30m"))
        #expect(text.contains("No Antigravity quota reading yet"))
    }

    private func sources() -> QuotaWatchSources {
        .init(claude: QuotaStore(), codex: CodexQuotaStore(), antigravity: AntigravityQuotaStore())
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
        #expect(text.contains("windows last heard 1h ago (stale)"))
        #expect(text.contains("5h: 0% used, 50% elapsed"))
        #expect(text.contains("No Codex quota reading yet"))
        #expect(text.contains("No Antigravity quota reading yet"))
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
        #expect(!text.contains("Claude"))
        #expect(text.contains("Codex quota, last heard 1h ago (stale)"))
        #expect(text.contains("0% used, 75% elapsed, resets in 15m"))
        #expect(text.contains("Secondary: 12% used, resets in 1h"))
        #expect(text.hasSuffix("Gemini 5h: 0% used"))
        let json = String(decoding: try report.jsonData(), as: UTF8.self)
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
