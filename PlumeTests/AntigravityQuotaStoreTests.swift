import Foundation
import Testing

@testable import Plume

@MainActor
struct AntigravityQuotaStoreTests {
    nonisolated private static let baseDate = ISO8601DateFormatter().date(from: "2026-12-19T12:00:00Z")!

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "AntigravityQuotaStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    // MARK: - Parser

    @Test func parsesLiveAgyUsageCommandDataEnvelope() {
        let json = #"{"conversation_id":"","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t97%\t2026-12-29T19:16:52Z\nGemini Models\tFive Hour Limit Remaining\t98%\t2026-12-23T10:15:59Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit...","groups":[{"name":"Gemini Models","description":"...","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"...","window":"weekly","remaining_fraction":0.9741738438606262,"reset_time":"2026-12-29T19:16:52Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","description":"...","window":"5h","remaining_fraction":0.9769682884216309,"reset_time":"2026-12-23T10:15:59Z"}]},{"name":"Claude and GPT models","description":"...","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1}]}]}}}"#

        let parsed = AntigravityQuotaParser.parse(data: Data(json.utf8))
        #expect(parsed != nil)
        #expect(parsed?.credits == nil)
        #expect(parsed?.windows.map(\.id) == ["gemini-5h", "3p-5h", "gemini-weekly", "3p-weekly"])

        let gemini5h = parsed?.windows[0]
        #expect(gemini5h?.groupName == "Gemini Models")
        #expect(gemini5h?.windowLabel == "5h")
        #expect(gemini5h?.durationMinutes == 300)
        #expect(gemini5h?.usedPercent == 2)
        #expect(gemini5h?.resetsAt == ISO8601DateFormatter().date(from: "2026-12-23T10:15:59Z"))

        let thirdParty5h = parsed?.windows[1]
        #expect(thirdParty5h?.groupName == "Claude and GPT models")
        #expect(thirdParty5h?.windowLabel == "5h")
        #expect(thirdParty5h?.usedPercent == 0)
        #expect(thirdParty5h?.resetsAt == nil)

        let geminiWeekly = parsed?.windows[2]
        #expect(geminiWeekly?.groupName == "Gemini Models")
        #expect(geminiWeekly?.windowLabel == "7d")
        #expect(geminiWeekly?.durationMinutes == 10_080)
        #expect(geminiWeekly?.usedPercent == 3)
        #expect(geminiWeekly?.resetsAt == ISO8601DateFormatter().date(from: "2026-12-29T19:16:52Z"))

        let thirdPartyWeekly = parsed?.windows[3]
        #expect(thirdPartyWeekly?.groupName == "Claude and GPT models")
        #expect(thirdPartyWeekly?.windowLabel == "7d")
        #expect(thirdPartyWeekly?.usedPercent == 0)
        #expect(thirdPartyWeekly?.resetsAt == nil)

        let store = AntigravityQuotaStore()
        #expect(store.record(jsonData: Data(json.utf8), at: Self.baseDate))
        #expect(store.hasDisplayableUsage)
        #expect(store.visibleWindows.map(\.id) == ["gemini-5h", "gemini-weekly"])
        #expect(!store.showsCreditsOnly)
    }

    @Test func parsesCommandDataCreditsAndPrecedingJSONLogLine() {
        let text = """
        {"level":"info","msg":"fetching usage"}
        {"conversation_id":"","status":"SUCCESS","command":{"name":"usage","data":{"groups":[],"credits":{"remaining_credits":420,"plan_name":"Ultra","upgrade_uri":"https://example.com/upgrade"}}}}
        """

        let parsed = AntigravityQuotaParser.parse(data: Data(text.utf8))
        #expect(parsed != nil)
        #expect(parsed?.windows.isEmpty == true)
        #expect(parsed?.credits == AntigravityCredits(
            remainingCredits: 420,
            planName: "Ultra",
            upgradeURI: "https://example.com/upgrade"
        ))
    }

    @Test func fakeUsageEmitsCommandDataEnvelope() throws {
        var server = FakeAntigravityUsageServer()
        server.recordTurn(at: Self.baseDate)
        let data = server.usageJSON(at: Self.baseDate)

        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["status"] as? String == "SUCCESS")
        let command = try #require(json["command"] as? [String: Any])
        #expect(command["name"] as? String == "usage")
        let commandData = try #require(command["data"] as? [String: Any])
        #expect(commandData["groups"] is [[String: Any]])
        #expect(commandData["credits"] is [String: Any])
    }

    @Test func parsesNestedQuotaAndCreditsAndOrdersShorterWindowFirst() {
        let json = """
        {
          "quota": {
            "description": "Account quota",
            "groups": [
              {
                "name": "Gemini",
                "description": "Gemini models",
                "buckets": [
                  {
                    "id": "bucket-7d",
                    "name": "7-day limit",
                    "description": "Weekly budget",
                    "window": "7d",
                    "disabled": false,
                    "remaining_fraction": 0.25,
                    "remaining_amount": 750,
                    "reset_time": "2026-12-25T12:00:00.500Z"
                  },
                  {
                    "id": "bucket-5h",
                    "name": "5-hour limit",
                    "description": "Rolling window",
                    "window": "5h",
                    "disabled": false,
                    "remaining_fraction": 0.654,
                    "remaining_amount": 120,
                    "reset_time": "2026-12-19T14:00:00Z"
                  }
                ]
              }
            ]
          },
          "credits": {
            "remaining_credits": 500,
            "plan_name": "Pro",
            "upgrade_uri": "https://example.com/upgrade"
          }
        }
        """

        let parsed = AntigravityQuotaParser.parse(data: Data(json.utf8))
        #expect(parsed != nil)
        #expect(parsed?.windows.map(\.id) == ["bucket-5h", "bucket-7d"])

        let fiveHour = parsed?.windows[0]
        #expect(fiveHour?.groupName == "Gemini")
        #expect(fiveHour?.bucketName == "5-hour limit")
        #expect(fiveHour?.description == "Rolling window")
        #expect(fiveHour?.windowLabel == "5h")
        #expect(fiveHour?.durationMinutes == 300)
        #expect(fiveHour?.usedPercent == 35)
        #expect(fiveHour?.remainingAmount == 120)
        #expect(fiveHour?.resetsAt == ISO8601DateFormatter().date(from: "2026-12-19T14:00:00Z"))
        #expect(fiveHour?.timeframe == "Gemini 5h")

        let sevenDay = parsed?.windows[1]
        #expect(sevenDay?.windowLabel == "7d")
        #expect(sevenDay?.durationMinutes == 10_080)
        #expect(sevenDay?.usedPercent == 75)
        #expect(sevenDay?.resetsAt != nil)

        #expect(parsed?.credits == AntigravityCredits(
            remainingCredits: 500,
            planName: "Pro",
            upgradeURI: "https://example.com/upgrade"
        ))
    }

    @Test func parsesTopLevelGroupsAndDeduplicatesIDs() {
        let json = """
        {
          "groups": [
            {
              "name": "Claude",
              "buckets": [
                {
                  "id": "shared-id",
                  "name": "Daily",
                  "window": "daily",
                  "remaining_fraction": 0.4
                },
                {
                  "id": "shared-id",
                  "name": "Duplicate",
                  "window": "5h",
                  "remaining_fraction": 0.1
                },
                {
                  "name": "Weekly",
                  "window": "weekly",
                  "remaining_fraction": 0.8
                }
              ]
            }
          ]
        }
        """

        let parsed = AntigravityQuotaParser.parse(data: Data(json.utf8))
        #expect(parsed != nil)
        #expect(parsed?.windows.count == 2)
        #expect(parsed?.windows[0].id == "shared-id")
        #expect(parsed?.windows[0].windowLabel == "24h")
        #expect(parsed?.windows[0].durationMinutes == 1_440)
        #expect(parsed?.windows[0].usedPercent == 60)
        #expect(parsed?.windows[1].id == "Claude/Weekly/7d")
        #expect(parsed?.windows[1].windowLabel == "7d")
        #expect(parsed?.windows[1].durationMinutes == 10_080)
        #expect(parsed?.windows[1].usedPercent == 20)
        #expect(parsed?.credits == nil)
    }

    @Test func skipsDisabledAndMissingRemainingFractionBucketsAndClampsPercent() {
        let json = """
        {
          "quota": {
            "groups": [
              {
                "name": "Gemini",
                "buckets": [
                  { "id": "disabled", "name": "Disabled", "window": "5h", "disabled": true, "remaining_fraction": 0.2 },
                  { "id": "missing-frac", "name": "No fraction", "window": "5h", "disabled": false },
                  { "id": "over-one", "name": "Over 1", "window": "5h", "remaining_fraction": 1.2 },
                  { "id": "negative", "name": "Negative", "window": "7d", "remaining_fraction": -0.3 }
                ]
              }
            ]
          }
        }
        """

        let parsed = AntigravityQuotaParser.parse(data: Data(json.utf8))
        #expect(parsed?.windows.map(\.id) == ["over-one", "negative"])
        #expect(parsed?.windows[0].usedPercent == 0)
        #expect(parsed?.windows[1].usedPercent == 100)
    }

    @Test func extractsJSONObjectIgnoringPreambleAndTrailingLines() {
        let text = """
        [info] fetching usage...
        {"quota":{"groups":[{"name":"Gemini","buckets":[{"id":"b1","name":"5h","window":"5h","remaining_fraction":0.5}]}]}}
        done!
        """

        let parsed = AntigravityQuotaParser.parse(data: Data(text.utf8))
        #expect(parsed?.windows.count == 1)
        #expect(parsed?.windows[0].usedPercent == 50)
    }

    @Test func rejectsMalformedOrUnrelatedJSON() {
        #expect(AntigravityQuotaParser.parse(data: Data("not json at all".utf8)) == nil)
        #expect(AntigravityQuotaParser.parse(data: Data("{}".utf8)) == nil)
        #expect(AntigravityQuotaParser.parse(data: Data("{\"hello\":\"world\"}".utf8)) == nil)
    }

    @Test func parsesWindowSpecsCleanly() {
        let fiveHour = AntigravityQuotaParser.parseWindowSpec("5h")
        #expect(fiveHour.label == "5h")
        #expect(fiveHour.durationMinutes == 300)

        let sevenDay = AntigravityQuotaParser.parseWindowSpec("7d")
        #expect(sevenDay.label == "7d")
        #expect(sevenDay.durationMinutes == 10_080)

        let weekly = AntigravityQuotaParser.parseWindowSpec("weekly")
        #expect(weekly.label == "7d")
        #expect(weekly.durationMinutes == 10_080)

        let daily = AntigravityQuotaParser.parseWindowSpec("daily")
        #expect(daily.label == "24h")
        #expect(daily.durationMinutes == 1_440)

        let oneWeek = AntigravityQuotaParser.parseWindowSpec("1w")
        #expect(oneWeek.label == "7d")
        #expect(oneWeek.durationMinutes == 10_080)

        let thirtyMin = AntigravityQuotaParser.parseWindowSpec("30m")
        #expect(thirtyMin.label == "30m")
        #expect(thirtyMin.durationMinutes == 30)

        let custom = AntigravityQuotaParser.parseWindowSpec("monthly")
        #expect(custom.label == "monthly")
        #expect(custom.durationMinutes == nil)
    }

    // MARK: - Store

    @Test func persistsRestoresAndResetsExpiredWindows() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let expiring = AntigravityQuotaWindow(
            id: "expiring",
            groupName: "Gemini",
            bucketName: "5-hour",
            description: nil,
            windowLabel: "5h",
            usedPercent: 80,
            remainingAmount: 20,
            durationMinutes: 300,
            resetsAt: Self.baseDate.addingTimeInterval(3600)
        )
        let active = AntigravityQuotaWindow(
            id: "active",
            groupName: "Gemini",
            bucketName: "7-day",
            description: nil,
            windowLabel: "7d",
            usedPercent: 40,
            remainingAmount: 600,
            durationMinutes: 10_080,
            resetsAt: Self.baseDate.addingTimeInterval(86_400)
        )
        let credits = AntigravityCredits(remainingCredits: 250, planName: "Ultra", upgradeURI: nil)

        let writer = AntigravityQuotaStore(defaults: defaults, now: Self.baseDate)
        writer.record(windows: [expiring, active], credits: credits, at: Self.baseDate)
        #expect(writer.hasDisplayableUsage)
        #expect(!writer.isStale(now: Self.baseDate.addingTimeInterval(60)))
        #expect(writer.isStale(now: Self.baseDate.addingTimeInterval(QuotaFreshness.staleAfter + 1)))

        let relaunched = AntigravityQuotaStore(defaults: defaults, now: Self.baseDate.addingTimeInterval(7200))
        #expect(relaunched.windows.count == 2)
        #expect(relaunched.windows[0].usedPercent == 0)
        #expect(relaunched.windows[0].resetsAt == nil)
        #expect(relaunched.windows[1].usedPercent == 40)
        #expect(relaunched.windows[1].resetsAt == active.resetsAt)
        #expect(relaunched.credits == credits)
        #expect(relaunched.receivedAt == Self.baseDate)
    }

    @Test func hasDisplayableUsageInjectAndClear() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AntigravityQuotaStore(defaults: defaults, now: Self.baseDate)
        #expect(!store.hasDisplayableUsage)

        let zeroWindow = AntigravityQuotaWindow(
            id: "zero",
            groupName: "Gemini",
            bucketName: "5h",
            description: nil,
            windowLabel: "5h",
            usedPercent: 0,
            remainingAmount: 100,
            durationMinutes: 300,
            resetsAt: nil
        )
        store.inject(windows: [zeroWindow], credits: nil, at: Self.baseDate)
        #expect(!store.hasDisplayableUsage)
        #expect(defaults.data(forKey: AntigravityQuotaStore.defaultsKey) == nil)

        let nonzero = AntigravityQuotaWindow(
            id: "nz",
            groupName: "Gemini",
            bucketName: "5h",
            description: nil,
            windowLabel: "5h",
            usedPercent: 25,
            remainingAmount: 75,
            durationMinutes: 300,
            resetsAt: nil
        )
        store.inject(windows: [nonzero], credits: AntigravityCredits(remainingCredits: 99, planName: "Pro", upgradeURI: nil), at: Self.baseDate)
        #expect(store.hasDisplayableUsage)
        #expect(defaults.data(forKey: AntigravityQuotaStore.defaultsKey) == nil)

        store.clear()
        #expect(store.windows.isEmpty)
        #expect(store.credits == nil)
        #expect(store.receivedAt == nil)
        #expect(!store.hasDisplayableUsage)
    }

    @Test func showsCreditsOnlyWhenNoWindowIsInUseButCreditsArrive() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AntigravityQuotaStore(defaults: defaults, now: Self.baseDate)
        let credits = AntigravityCredits(remainingCredits: 500, planName: "Pro", upgradeURI: nil)
        func window(usedPercent: Int) -> AntigravityQuotaWindow {
            AntigravityQuotaWindow(
                id: "w", groupName: "Gemini", bucketName: "5h", description: nil, windowLabel: "5h",
                usedPercent: usedPercent, remainingAmount: Int64(100 - usedPercent), durationMinutes: 300, resetsAt: nil
            )
        }

        #expect(!store.showsCreditsOnly)

        store.inject(windows: [], credits: nil, at: Self.baseDate)
        #expect(!store.showsCreditsOnly)

        store.inject(windows: [], credits: credits, at: Self.baseDate)
        #expect(store.showsCreditsOnly)

        store.inject(windows: [window(usedPercent: 0)], credits: credits, at: Self.baseDate)
        #expect(store.showsCreditsOnly)

        store.inject(windows: [window(usedPercent: 10)], credits: credits, at: Self.baseDate)
        #expect(!store.showsCreditsOnly)
    }

    // MARK: - Poller

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private final class FetchStub: @unchecked Sendable {
        var calls = 0
        var shouldFail = false
        var payload = Data(#"{"quota":{"groups":[{"name":"Gemini","buckets":[{"id":"b1","name":"5h","window":"5h","remaining_fraction":0.7}]}]}}"#.utf8)
    }

    @Test func pollerThrottlesTurnEndBacksOffOnFailureAndResetsOnSuccess() async {
        let store = AntigravityQuotaStore()
        let clock = Clock(Self.baseDate)
        let stub = FetchStub()

        let poller = AntigravityUsagePoller(
            store: store,
            isCLIInstalled: { true },
            fetcher: {
                stub.calls += 1
                if stub.shouldFail { throw AntigravityUsagePoller.FetchError.nonZeroExit(1, "boom") }
                return stub.payload
            },
            now: { clock.now },
            canPoll: false
        )

        // Initial poll succeeds.
        let first = await poller.pollNow()
        #expect(first)
        #expect(stub.calls == 1)
        #expect(store.windows.first?.usedPercent == 30)
        #expect(poller.consecutiveFailures == 0)
        #expect(poller.lastOutcome == .success)

        // Turn-end before throttle window elapses is suppressed.
        clock.now = Self.baseDate.addingTimeInterval(ClaudeUsagePollSchedule.turnEndThrottle - 1)
        await poller.pollAtTurnEnd()
        #expect(stub.calls == 1)

        // Turn-end after throttle window triggers fetch and fails.
        stub.shouldFail = true
        clock.now = Self.baseDate.addingTimeInterval(ClaudeUsagePollSchedule.turnEndThrottle + 1)
        await poller.pollAtTurnEnd()
        #expect(stub.calls == 2)
        #expect(poller.consecutiveFailures == 1)
        #expect(poller.lastOutcome == .failed)

        // Regular poll inside failure backoff window is suppressed.
        let failedAt = clock.now
        clock.now = failedAt.addingTimeInterval(ClaudeUsagePollSchedule.interval - 1)
        await poller.pollIfDue()
        #expect(stub.calls == 2)

        // Second failure doubles backoff.
        clock.now = failedAt.addingTimeInterval(ClaudeUsagePollSchedule.interval + 1)
        await poller.pollIfDue()
        #expect(stub.calls == 3)
        #expect(poller.consecutiveFailures == 2)

        let secondFailedAt = clock.now
        clock.now = secondFailedAt.addingTimeInterval(ClaudeUsagePollSchedule.interval + 1)
        await poller.pollIfDue()
        #expect(stub.calls == 3)

        // Success resets backoff.
        stub.shouldFail = false
        clock.now = secondFailedAt.addingTimeInterval(ClaudeUsagePollSchedule.interval * 2 + 1)
        await poller.pollIfDue()
        #expect(stub.calls == 4)
        #expect(poller.consecutiveFailures == 0)
        #expect(poller.lastOutcome == .success)
    }

    @Test func pollerSkipsWhenCLINotInstalledOrSuspended() async {
        let store = AntigravityQuotaStore()
        let stub = FetchStub()
        var installed = false

        let poller = AntigravityUsagePoller(
            store: store,
            isCLIInstalled: { installed },
            fetcher: {
                stub.calls += 1
                return stub.payload
            },
            now: { Self.baseDate },
            canPoll: false
        )

        let skipped = await poller.pollNow()
        #expect(!skipped)
        #expect(stub.calls == 0)
        #expect(poller.lastOutcome == .skipped)

        installed = true
        poller.isSuspended = true
        let suspended = await poller.pollNow()
        #expect(!suspended)
        #expect(stub.calls == 0)
    }

    // MARK: - Fetch process

    /// A background child keeps stdout open after the shell exits; the timeout
    /// still has to end the fetch. Before it, the fetch waited for the child and
    /// returned its stdout.
    @Test func fetchTimesOutWhileAnInheritedPipeStaysOpen() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("agy-usage-\(UUID().uuidString).pid")
        defer {
            if let pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
                kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: pidFile)
        }
        let command = "sleep 600 & echo $! > \(shellQuoted(pidFile.path)); echo hi"

        do {
            _ = try await AntigravityUsagePoller.runCapturingStdout(command, timeout: .milliseconds(300))
            Issue.record("expected the fetch to time out")
        } catch AntigravityUsagePoller.FetchError.timedOut {
        }
    }

    @Test func fetchReturnsStdoutOnCleanExit() async throws {
        let data = try await AntigravityUsagePoller.runCapturingStdout("echo hi", timeout: .seconds(86_400))
        #expect(String(data: data, encoding: .utf8) == "hi\n")
    }

    // MARK: - Fake usage

    @Test func fakeUsageSpendsQuotaPerTurnAndShowsOnTheNextFetch() async throws {
        let clock = Clock(Self.baseDate)
        let fake = FakeAntigravityUsage(now: { clock.now }, failsFetches: false)
        let store = AntigravityQuotaStore()
        let poller = AntigravityUsagePoller(
            store: store,
            isCLIInstalled: { true },
            fetcher: { try await fake.fetch() },
            now: { clock.now },
            canPoll: false
        )

        #expect(await poller.pollNow())
        #expect(store.windows.map(\.usedPercent) == [0, 0])
        #expect(store.credits == AntigravityCredits(remainingCredits: 1_000, planName: "Fake Pro", upgradeURI: nil))

        fake.recordTurn()
        fake.recordTurn()
        #expect(store.windows.map(\.usedPercent) == [0, 0])

        #expect(await poller.pollNow())
        #expect(store.windows.map(\.windowLabel) == ["5h", "7d"])
        #expect(store.windows.map(\.usedPercent) == [20, 4])
        #expect(store.windows.first?.resetsAt == Self.baseDate.addingTimeInterval(5 * 3600))
        #expect(store.credits?.remainingCredits == 950)
    }

    @Test func fakeUsageRefillsAWindowOnceItElapses() {
        var server = FakeAntigravityUsageServer()
        server.recordTurn(at: Self.baseDate)

        let later = server.usageJSON(at: Self.baseDate.addingTimeInterval(5 * 3600))
        let windows = AntigravityQuotaParser.parse(data: later)?.windows

        #expect(windows?.map(\.usedPercent) == [0, 2])
    }

    @Test func fakeUsageFailsWhenAsked() async {
        let fake = FakeAntigravityUsage(now: { Self.baseDate }, failsFetches: true)
        #expect(throws: AntigravityUsagePoller.FetchError.self) { try fake.fetch() }
    }

    @Test func fakeCreditsOnlyUsageReportsCreditsAndNoWindows() async throws {
        let fake = FakeAntigravityUsage(server: .creditsOnly, now: { Self.baseDate }, failsFetches: false)
        let store = AntigravityQuotaStore()
        let poller = AntigravityUsagePoller(
            store: store,
            isCLIInstalled: { true },
            fetcher: { try await fake.fetch() },
            now: { Self.baseDate },
            canPoll: false
        )

        fake.recordTurn()
        #expect(await poller.pollNow())
        #expect(store.windows.isEmpty)
        #expect(store.credits == AntigravityCredits(remainingCredits: 975, planName: "Fake Pro", upgradeURI: "https://example.com/upgrade"))
        #expect(store.showsCreditsOnly)
        #expect(FakeAntigravityUsage.serverFromEnvironment(["PLUME_ACP_FAKE_USAGE": "credits-only"]) == .creditsOnly)
    }

    @Test func fakeUsageIsDeterministic() {
        var first = FakeAntigravityUsageServer()
        var second = FakeAntigravityUsageServer()
        first.recordTurn(at: Self.baseDate)
        second.recordTurn(at: Self.baseDate)
        #expect(first.usageJSON(at: Self.baseDate) == second.usageJSON(at: Self.baseDate))
    }
}
