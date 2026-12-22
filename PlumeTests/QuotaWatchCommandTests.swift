import Foundation
import Testing
@testable import Plume

/// `plume quota watch` and `unwatch`: arguments, wire form and output.
struct QuotaWatchCommandTests {
    private func parse(_ arguments: String...) throws -> CLIInvocation {
        try CLICommandLine.parse(["quota"] + arguments, executableName: "plume")
    }

    @Test func watchTakesThresholdsAndQuiet() throws {
        #expect(try parse("watch") == .quotaWatch(thresholds: nil, quiet: false))
        #expect(try parse("watch", "--at", "70,90") == .quotaWatch(thresholds: [70, 90], quiet: false))
        #expect(try parse("watch", "--quiet", "--at", "90, 1,100") == .quotaWatch(thresholds: [1, 90, 100], quiet: true))
        #expect(try parse("unwatch") == .quotaUnwatch)
        #expect(try parse("--json") == .quota(json: true))
    }

    @Test(arguments: [
        ["watch", "--at"], ["watch", "--at", ""], ["watch", "--at", "0"], ["watch", "--at", "101"], ["watch", "--at", "70,x"],
        ["watch", "--at", "0.7"], ["watch", "70"], ["watch", "--json"], ["unwatch", "now"], ["wotch"],
    ])
    func badArgumentsAreUsageErrors(_ arguments: [String]) {
        #expect(throws: CLIUsageError.self) { try CLICommandLine.parse(["quota"] + arguments, executableName: "plume") }
    }

    /// A subagent's `PLUME_TAB_ID` names the tab of the agent that started it.
    @Test func aSubagentIsRefused() {
        let tab = LoginShellCommand.plumeEnvironment(taskID: UUID(), tabID: UUID(), socketPath: nil, bundleID: nil)
        #expect(QuotaWatchCommand.refusal(environment: tab) == nil)
        let subagent = LoginShellCommand.plumeEnvironment(
            taskID: UUID(), tabID: UUID(), socketPath: nil, bundleID: nil, isSubagent: true
        )
        #expect(QuotaWatchCommand.refusal(environment: subagent)?.contains("subagent can't watch the quota") == true)
        #expect(LoginShellCommand.instanceKeys.contains("PLUME_SUBAGENT"))
        let antigravity = ACPCommand.environment(taskID: UUID(), tabID: UUID(), isSubagent: true, socketPath: nil, bundleID: nil)
        #expect(antigravity["PLUME_SUBAGENT"] == "1")
    }

    @Test(arguments: [
        (CLIRequest.watchQuota(.init(tabID: UUID(), thresholds: [70], quiet: true)), "quota.watch"),
        (.watchQuota(.init(tabID: UUID(), quiet: false)), "quota.watch"),
        (.unwatchQuota(.init(tabID: UUID())), "quota.unwatch"),
    ])
    func requestsRoundTrip(_ request: CLIRequest, name: String) throws {
        let line = try CLILineCodec.encode(request)
        #expect(try CLILineCodec.decode(CLIRequest.self, from: line.dropLast()) == request)
        let json = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        #expect(json?["command"] as? String == name)
    }

    @Test func theReportSaysUsageWhatIsAheadAndTheEnd() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var report = QuotaWatchReport(
            provider: "Claude",
            windows: [
                .init(label: "5h", percentUsed: 72, resetsAt: now.addingTimeInterval(4200), ahead: [90, 95, 100]),
                .init(label: "7d", percentUsed: 99, resetsAt: nil, ahead: []),
            ],
            endWindow: "5h", endsAt: now.addingTimeInterval(4200), isQuiet: false, fullUsage: .onlyWithCredits
        )
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(report.text(now: now, timeZone: utc) == """
            Watching the Claude quota for this tab.
            5h: 72% used, resets in 1h 10m (Fri 9:10 AM); alerts at 90%, 95%, 100%
            7d: 99% used; no alerts left before it resets
            The 100% alert comes only while usage credits are on.
            The watch ends when the 5h window resets.
            An alert starts a turn if you are idle.
            """)

        report.groupsEndApart = true
        #expect(report.text(now: now).contains("Each model group's alerts stop when its own shortest window resets."))

        report.windows = []
        report.endWindow = nil
        report.endsAt = nil
        report.isQuiet = true
        report.fullUsage = .never
        let text = report.text(now: now)
        #expect(text.contains("No reading yet"))
        #expect(text.contains("No alert comes at 100%"))
        #expect(text.contains("its reset time isn't known yet"))
        #expect(text.contains("Quiet: an alert never starts a turn"))

        var response = CLIResponse.success
        response.quotaWatch = report
        response.endedQuotaWatch = true
        let line = try CLILineCodec.encode(response)
        #expect(try CLILineCodec.decode(CLIResponse.self, from: line.dropLast()) == response)
    }
}
