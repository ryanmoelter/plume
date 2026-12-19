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
