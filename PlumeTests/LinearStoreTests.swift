import Testing
import Foundation
import SwiftData
import Synchronization
@testable import Plume

/// Routing, batching, delta sync and failure handling across several fake
/// workspaces, with no Keychain and no network.
@MainActor
struct LinearStoreTests {
    private struct Harness {
        let store: LinearStore
        let accounts: LinearAccounts
    }

    /// Accounts are added in `workspaces` order, which is the order a shared
    /// team key's workspaces are tried in. The key for each is `key-<orgID>`.
    private func makeHarness(
        _ workspaces: [FakeLinearWorkspace],
        cacheDirectory: URL? = nil,
        now: @escaping () -> Date = Date.init
    ) async throws -> Harness {
        var byKey: [String: FakeLinearWorkspace] = [:]
        for workspace in workspaces { byKey["key-\(workspace.account.orgID)"] = workspace }
        let accounts = LinearAccounts(
            defaults: LinearTestFixtures.scratchDefaults(),
            secrets: InMemorySecretStore(),
            clientFactory: LinearTestFixtures.factory(byKey)
        )
        let store = LinearStore(accounts: accounts, cacheDirectory: cacheDirectory, now: now)
        for workspace in workspaces {
            try await accounts.add(apiKey: "key-\(workspace.account.orgID)")
        }
        await store.settle()
        return Harness(store: store, accounts: accounts)
    }

    private func waitForIssueCalls(_ workspace: FakeLinearWorkspace, count: Int) async {
        for _ in 0..<1_000 where await workspace.issueCalls.count < count {
            await Task.yield()
        }
    }

    @Test func eachIdentifierGoesOnlyToTheWorkspaceOwningItsTeamKey() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["DROID"])
        let harness = try await makeHarness([a, b])

        harness.store.setWanted(["PLUME-1", "DROID-2"], owner: UUID())
        await harness.store.settle()

        #expect(await a.issueCalls == [["PLUME-1"]])
        #expect(await b.issueCalls == [["DROID-2"]])
    }

    @Test func aSharedTeamKeyQueriesBothAndKeepsTheOneThatFindsIt() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1", title: "From B")
        await b.set(issues: ["PLUME-1": issue])
        let harness = try await makeHarness([a, b])

        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-1") == .issue(issue))
        #expect(await a.issueCalls.count == 1)
        #expect(await b.issueCalls.count == 1)

        harness.store.sync()
        await harness.store.settle()
        #expect(await a.issueCalls.count == 1)
        #expect(await b.issueCalls.count == 1)
        #expect(await a.deltaCalls.count == 1)
        #expect(await b.deltaCalls.count == 1)
        #expect(harness.store.state(for: "PLUME-1") == .issue(issue))
    }

    @Test func aSharedTeamKeyIsNotFoundOnlyOnceEveryWorkspaceSaysSo() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a, b])

        harness.store.setWanted(["PLUME-9"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-9") == .notFound)
    }

    @Test func removingAWorkspaceResolvesASharedKeyStillWaitingOnIt() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a, b])
        await a.holdIssueFetches()

        harness.store.setWanted(["PLUME-9"], owner: UUID())
        await waitForIssueCalls(a, count: 1)
        await waitForIssueCalls(b, count: 1)
        for _ in 0..<50 { await Task.yield() }
        #expect(harness.store.state(for: "PLUME-9") == .loading)

        try harness.accounts.remove(orgID: "A")
        await a.releaseIssueFetches()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-9") == .notFound)
    }

    @Test func wantsFromManyOwnersInOneTurnShareOneRequest() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])

        harness.store.setWanted(["PLUME-1"], owner: UUID())
        harness.store.setWanted(["PLUME-2"], owner: UUID())
        harness.store.setWanted(["PLUME-3", "PLUME-1"], owner: UUID())
        await harness.store.settle()

        #expect(await a.issueCalls == [["PLUME-1", "PLUME-2", "PLUME-3"]])
    }

    @Test func aWorkspaceHasOneRequestInFlightAndQueuesTheRest() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        await a.holdIssueFetches()

        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await waitForIssueCalls(a, count: 1)
        harness.store.setWanted(["PLUME-2"], owner: UUID())
        harness.store.setWanted(["PLUME-3"], owner: UUID())
        for _ in 0..<50 { await Task.yield() }
        #expect(await a.issueCalls.count == 1)

        await a.releaseIssueFetches()
        await harness.store.settle()
        #expect(await a.issueCalls == [["PLUME-1"], ["PLUME-2", "PLUME-3"]])
    }

    @Test func anUnchangedAnswerIsNotRepublished() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1")])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let publishes = Mutex(0)
        withObservationTracking {
            _ = harness.store.state(for: "PLUME-1")
        } onChange: {
            publishes.withLock { $0 += 1 }
        }
        harness.store.sync()
        await harness.store.settle()

        #expect(await a.deltaCalls.count == 1)
        #expect(publishes.withLock { $0 } == 0)
    }

    @Test func aFailureKeepsTheLastGoodIssueAsStale() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1")
        await a.set(issues: ["PLUME-1": issue])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        await a.set(issueError: LinearError.failed("boom"))
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1") == .stale(issue, reason: "boom"))
        #expect(harness.store.accountStatus(orgID: "A") == .failed("boom"))
    }

    @Test func aRateLimitedWorkspacePausesAloneUntilItsReset() async throws {
        let until = Date().addingTimeInterval(600)
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["DROID"])
        await a.set(issueError: LinearError.rateLimited(until: until))
        let harness = try await makeHarness([a, b])

        harness.store.setWanted(["PLUME-1", "DROID-1"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-1") == .rateLimited(until: until))
        #expect(harness.store.accountStatus(orgID: "A") == .rateLimited(until: until))
        #expect(harness.store.state(for: "DROID-1") == .notFound)

        harness.store.sync()
        harness.store.setWanted(["PLUME-2"], owner: UUID())
        await harness.store.settle()
        #expect(await a.issueCalls.count == 1)
        #expect(await a.deltaCalls.isEmpty)
        #expect(await b.deltaCalls.count == 1)
    }

    @Test func aLaterCatalogSuccessReconnectsAFailedAccount() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalogError: LinearError.failed("offline"))
        let harness = try await makeHarness([a])
        #expect(harness.store.accountStatus(orgID: "A") == .failed("offline"))

        await a.set(catalogError: nil)
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.accountStatus(orgID: "A") == .connected)
    }

    @Test func aRateLimitedStatusClearsOnceThePauseHasPassed() async throws {
        final class Clock { var date = Date(timeIntervalSince1970: 1_000_000) }
        let clock = Clock()
        let until = clock.date.addingTimeInterval(600)
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issueError: LinearError.rateLimited(until: until))
        let harness = try await makeHarness([a], now: { clock.date })
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.accountStatus(orgID: "A") == .rateLimited(until: until))

        clock.date = until.addingTimeInterval(1)
        await a.set(issueError: nil)
        harness.store.setWanted(["PLUME-2"], owner: UUID())
        await harness.store.settle()

        #expect(harness.store.accountStatus(orgID: "A") == .connected)
    }

    @Test func aLowBudgetSkipsOnlyThatWorkspacesPolls() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["DROID"])
        await a.set(rateLimit: LinearRateLimit(limit: 1_500, remaining: 100, resetAt: Date().addingTimeInterval(600)))
        await b.set(rateLimit: LinearRateLimit(limit: 1_500, remaining: 1_400, resetAt: Date().addingTimeInterval(600)))
        let harness = try await makeHarness([a, b])
        harness.store.setWanted(["PLUME-1", "DROID-1"], owner: UUID())
        await harness.store.settle()

        harness.store.sync()
        await harness.store.settle()

        #expect(await a.deltaCalls.isEmpty)
        #expect(await b.deltaCalls.count == 1)
    }

    @Test func anUnauthorizedWorkspaceStopsAloneUntilItsKeyChanges() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["DROID"])
        await a.set(issueError: LinearError.unauthorized)
        let harness = try await makeHarness([a, b])

        harness.store.setWanted(["PLUME-1", "DROID-1"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-1") == .unauthorized)
        #expect(harness.store.accountStatus(orgID: "A") == .unauthorized)
        #expect(harness.store.accountStatus(orgID: "B") == .connected)

        harness.store.sync()
        harness.store.setWanted(["PLUME-2"], owner: UUID())
        await harness.store.settle()
        #expect(await a.issueCalls.count == 1)
        #expect(await a.deltaCalls.isEmpty)
        #expect(await b.deltaCalls.count == 1)
        #expect(harness.store.state(for: "PLUME-2") == .unauthorized)

        let issue = LinearTestFixtures.issue("PLUME-1")
        await a.set(issueError: nil)
        await a.set(issues: ["PLUME-1": issue])
        try await harness.accounts.add(apiKey: "key-A")
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-1") == .issue(issue))
        #expect(harness.store.accountStatus(orgID: "A") == .connected)
    }

    @Test func releasingTheLastOwnerKeepsTheStateAndStopsLookingItUp() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1")
        await a.set(issues: ["PLUME-1": issue])
        let harness = try await makeHarness([a])
        let first = UUID()
        let second = UUID()
        harness.store.setWanted(["PLUME-1"], owner: first)
        harness.store.setWanted(["PLUME-1"], owner: second)
        await harness.store.settle()

        harness.store.setWanted([], owner: first)
        harness.store.setWanted([], owner: second)
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1") == .issue(issue))
        #expect(await a.issueCalls.count == 1)
    }

    @Test func aReturningRowReadsTheCacheAndASyncVerifiesItOnceDue() async throws {
        let clock = TestClock()
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1")
        await a.set(issues: ["PLUME-1": issue])
        let harness = try await makeHarness([a], now: clock.now)
        let row = UUID()
        harness.store.setWanted(["PLUME-1"], owner: row)
        await harness.store.settle()

        harness.store.setWanted([], owner: row)
        clock.advance(LinearStore.verifyInterval + 1)
        harness.store.setWanted(["PLUME-1"], owner: row)
        #expect(harness.store.state(for: "PLUME-1") == .issue(issue))
        await harness.store.settle()
        #expect(await a.issueCalls.count == 1)

        harness.store.sync()
        await harness.store.settle()
        #expect(await a.issueCalls.count == 2)

        harness.store.sync()
        await harness.store.settle()
        #expect(await a.issueCalls.count == 2)
    }

    @Test func anActivationSyncIsSkippedWithinItsIntervalOfTheLastSync() async throws {
        let clock = TestClock()
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a], now: clock.now)
        harness.store.sync()
        await harness.store.settle()
        #expect(await a.deltaCalls.count == 1)

        clock.advance(LinearStore.activationSyncInterval - 1)
        harness.store.syncOnActivation()
        await harness.store.settle()
        #expect(await a.deltaCalls.count == 1)

        clock.advance(2)
        harness.store.syncOnActivation()
        await harness.store.settle()
        #expect(await a.deltaCalls.count == 2)
    }

    @Test func anAnswerFromARemovedKeyNeverApplies() async throws {
        let old = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let new = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1")
        await old.set(issueError: LinearError.unauthorized)
        await new.set(issues: ["PLUME-1": issue])
        let accounts = LinearAccounts(
            defaults: LinearTestFixtures.scratchDefaults(),
            secrets: InMemorySecretStore(),
            clientFactory: LinearTestFixtures.factory(["old": old, "new": new])
        )
        let store = LinearStore(accounts: accounts, cacheDirectory: nil)
        try await accounts.add(apiKey: "old")
        await store.settle()
        await old.holdIssueFetches()
        store.setWanted(["PLUME-1"], owner: UUID())
        await waitForIssueCalls(old, count: 1)

        try accounts.remove(orgID: "A")
        try await accounts.add(apiKey: "new")
        await waitForIssueCalls(new, count: 1)
        await old.releaseIssueFetches()
        await store.settle()

        #expect(store.state(for: "PLUME-1") == .issue(issue))
        #expect(store.accountStatus(orgID: "A") == .connected)
        #expect(await new.catalogCalls == 1)
    }

    @Test func aSharedKeyBlockedInOneWorkspaceAndMissingInTheOtherPublishesTheBlocker() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        await a.set(issueError: LinearError.unauthorized)
        let harness = try await makeHarness([a, b])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.accountStatus(orgID: "A") == .unauthorized)

        harness.store.setWanted(["PLUME-9"], owner: UUID())
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-9") == .unauthorized)
        #expect(await a.issueCalls.count == 1)
    }

    @Test func anErrorScopedToOneIssueKeepsItStale() async throws {
        let clock = TestClock()
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1")
        let other = LinearTestFixtures.issue("PLUME-2")
        await a.set(issues: ["PLUME-1": issue, "PLUME-2": other])
        let harness = try await makeHarness([a], now: clock.now)
        harness.store.setWanted(["PLUME-1", "PLUME-2"], owner: UUID())
        await harness.store.settle()

        await a.set(issues: ["PLUME-2": other])
        await a.set(issueFailures: ["PLUME-1": "Internal error"])
        clock.advance(LinearStore.verifyInterval + 1)
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1") == .stale(issue, reason: "Internal error"))
        #expect(harness.store.state(for: "PLUME-2") == .issue(other))
        #expect(harness.store.accountStatus(orgID: "A") == .connected)
    }

    @Test func aFetchCancelledByResetAppliesNothing() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1")])
        let harness = try await makeHarness([a])
        await a.holdIssueFetches()
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await waitForIssueCalls(a, count: 1)

        harness.store.reset()
        await a.releaseIssueFetches()
        for _ in 0..<200 { await Task.yield() }

        #expect(harness.store.accountStatus(orgID: "A") == .unknown)
        #expect(harness.store.state(for: "PLUME-1") == nil)
    }

    @Test func oneIssuesChangeDoesNotInvalidateAnotherIssuesReader() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1"), "PLUME-2": LinearTestFixtures.issue("PLUME-2")])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1", "PLUME-2"], owner: UUID())
        await harness.store.settle()

        let invalidations = Mutex(0)
        withObservationTracking {
            _ = harness.store.state(for: "PLUME-1")
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        let renamed = LinearTestFixtures.issue("PLUME-2", title: "Renamed")
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1"), "PLUME-2": renamed])
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-2") == .issue(renamed))
        #expect(invalidations.withLock { $0 } == 0)
    }

    @Test func aTeamKeyNoCatalogHasIsNoWorkspaceAndNeverFetched() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])

        harness.store.setWanted(["ZZZ-1"], owner: UUID())
        await harness.store.settle()

        #expect(harness.store.state(for: "ZZZ-1") == .noWorkspace)
        #expect(await a.issueCalls.isEmpty)
    }

    @Test func aNewWriteRefetchesItsIssueEarly() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let tab = UUID()
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let write = LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "Done", subagent: nil, outcome: .succeeded)
        harness.store.replaceActivity(tabID: tab, evidence: [write])
        await harness.store.settle()
        harness.store.replaceActivity(tabID: tab, evidence: [write])
        await harness.store.settle()

        #expect(await a.issueCalls.count == 2)
    }

    @Test func aWriteRefetchesOnlyOnceItsResultArrives() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let tab = UUID()
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let pending = LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "Done", subagent: nil, outcome: .pending)
        harness.store.replaceActivity(tabID: tab, evidence: [pending])
        await harness.store.settle()
        #expect(await a.issueCalls.count == 1)

        let landed = LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "Done", subagent: nil, outcome: .succeeded)
        harness.store.replaceActivity(tabID: tab, evidence: [landed])
        await harness.store.settle()
        #expect(await a.issueCalls.count == 2)
    }

    @Test func aStartRequestIsReportedOnlyOnceItSucceeds() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        var reports: [Set<String>] = []
        harness.store.onAgentStarted = { reports.append($1); return true }
        let tab = UUID()
        func start(_ outcome: LinearCallOutcome) -> LinearEvidence {
            LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "In Progress", subagent: nil, outcome: outcome)
        }

        harness.store.replaceActivity(tabID: tab, evidence: [start(.pending)])
        harness.store.replaceActivity(tabID: tab, evidence: [start(.failed)])
        #expect(reports.isEmpty)

        harness.store.replaceActivity(tabID: tab, evidence: [start(.failed), start(.succeeded)])
        #expect(reports == [["PLUME-1"]])
    }

    @Test func aStartRequestNoTaskTookIsReportedAgainUntilOneDoes() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        var accepts = false
        var reports: [Set<String>] = []
        harness.store.onAgentStarted = { reports.append($1); return accepts }
        let tab = UUID()
        let start = LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "In Progress", subagent: nil, outcome: .succeeded)

        harness.store.replaceActivity(tabID: tab, evidence: [start])
        harness.store.replaceActivity(tabID: tab, evidence: [start])
        #expect(reports == [["PLUME-1"], ["PLUME-1"]])

        accepts = true
        harness.store.replaceActivity(tabID: tab, evidence: [start])
        harness.store.replaceActivity(tabID: tab, evidence: [start])
        #expect(reports.count == 3)
    }

    @Test func anAgentStartedIssueIsReportedOncePerTab() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        var reports: [(UUID, Set<String>)] = []
        harness.store.onAgentStarted = { reports.append(($0, $1)); return true }
        let tab = UUID()
        let start = LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "In Progress", subagent: nil, outcome: .succeeded)

        harness.store.replaceActivity(tabID: tab, evidence: [start])
        harness.store.replaceActivity(tabID: tab, evidence: [start, start])

        #expect(reports.count == 1)
        #expect(reports.first?.0 == tab)
        #expect(reports.first?.1 == ["PLUME-1"])
    }

    /// A state named rather than typed resolves only once the catalog exists.
    @Test func anAgentStartedIssueIsReportedWhenItsCatalogArrivesLate() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalogError: LinearError.failed("offline"))
        let harness = try await makeHarness([a])
        var reports: [Set<String>] = []
        harness.store.onAgentStarted = { reports.append($1); return true }
        let start = LinearEvidence(identifier: "PLUME-1", tool: "save_issue", requestedState: "In Progress", subagent: nil, outcome: .succeeded)

        harness.store.replaceActivity(tabID: UUID(), evidence: [start])
        #expect(reports.isEmpty)

        await a.set(catalogError: nil)
        harness.store.sync()
        await harness.store.settle()

        #expect(reports == [["PLUME-1"]])
    }

    @Test func aCachedCatalogLoadsBeforeTheNetworkAnswers() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cached = LinearCatalog(orgID: "A", teams: [LinearTestFixtures.team(key: "CACHE")], fetchedAt: Date())
        try JSONEncoder().encode(cached).write(to: directory.appending(path: "catalog-A.json"))

        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalogError: LinearError.failed("offline"))
        let harness = try await makeHarness([a], cacheDirectory: directory)
        #expect(harness.store.teamKeys.isEmpty)

        harness.store.start()
        defer { harness.store.reset() }
        await harness.store.settle()
        #expect(harness.store.teamKeys == ["CACHE"])
    }

    @Test func aCachedCatalogWithoutStatePositionsIsRefetchedOnTheNextSyncTick() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cached = LinearCatalog(orgID: "A", teams: [LinearTestFixtures.team(key: "CACHE")], fetchedAt: Date())
        #expect(!cached.hasStatePositions)
        try JSONEncoder().encode(cached).write(to: directory.appending(path: "catalog-A.json"))

        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalogError: LinearError.failed("offline"))
        let harness = try await makeHarness([a], cacheDirectory: directory)
        harness.store.start()
        defer { harness.store.reset() }
        await harness.store.settle()
        #expect(harness.store.teamKeys == ["CACHE"])

        await a.set(catalogError: nil)
        harness.store.sync()
        await harness.store.settle()
        #expect(harness.store.teamKeys == ["PLUME"])
    }

    private func startedCatalog(_ orgID: String, positions: [Double]) -> LinearCatalog {
        let states = positions.enumerated().map {
            LinearWorkflowState(id: "\(orgID)\($0.offset)", name: "S", type: .started, color: "#000000", position: $0.element)
        }
        let team = LinearTeam(id: "t\(orgID)", key: "PLUME", name: "Plume", states: states)
        return LinearCatalog(orgID: orgID, teams: [team], fetchedAt: Date())
    }

    private func startedIssue(_ identifier: String, position: Double, title: String = "An issue") -> LinearIssue {
        LinearIssue(
            identifier: identifier,
            title: title,
            url: "https://linear.app/x/issue/\(identifier)",
            stateName: "In Progress",
            stateType: .started,
            stateColor: "#f2c94c",
            statePosition: position,
            assigneeName: nil,
            teamKey: LinearIdentifier.teamKey(of: identifier)
        )
    }

    @Test func aPublishedIssueReadsProgressFromItsOwnWorkspace() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        await a.set(catalog: startedCatalog("A", positions: [1, 2]))
        await b.set(catalog: startedCatalog("B", positions: [1, 2, 3]))
        await b.set(issues: ["PLUME-1": startedIssue("PLUME-1", position: 2)])
        let harness = try await makeHarness([a, b])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1")?.issue?.startedProgress == .half)
    }

    @Test func aPublishedIssueFollowsTheWorkspaceThatOwnsIt() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        await a.set(catalog: startedCatalog("A", positions: [1, 2]))
        await b.set(catalog: startedCatalog("B", positions: [1, 2, 3]))
        await a.set(issues: ["PLUME-1": startedIssue("PLUME-1", position: 2, title: "from A")])
        await b.set(issues: ["PLUME-1": startedIssue("PLUME-1", position: 2, title: "from B")])
        let harness = try await makeHarness([a, b])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let issue = try #require(harness.store.state(for: "PLUME-1")?.issue)
        #expect(issue.startedProgress == (issue.title == "from A" ? .threeQuarters : .half))
    }

    @Test func aMovedIssueReadsProgressFromTheWorkspaceThatAnsweredTheRequest() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["PLUME"])
        await a.set(catalog: startedCatalog("A", positions: [1, 2]))
        await b.set(catalog: startedCatalog("B", positions: [1, 2, 3]))
        await b.set(issues: ["PLUME-1": startedIssue("PLUME-5", position: 2)])
        let harness = try await makeHarness([a, b])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1")?.issue?.identifier == "PLUME-5")
        #expect(harness.store.state(for: "PLUME-1")?.issue?.startedProgress == .half)
    }

    @Test func aCatalogChangeReResolvesPublishedProgress() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalog: startedCatalog("A", positions: [1, 2]))
        await a.set(issues: ["PLUME-1": startedIssue("PLUME-1", position: 2)])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-1")?.issue?.startedProgress == .threeQuarters)

        await a.set(catalog: startedCatalog("A", positions: [1, 2, 3]))
        harness.store.refreshCatalog(orgID: "A")
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1")?.issue?.startedProgress == .half)
    }

    @Test func mentionsAndChipsCarryTheResolvedProgress() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalog: startedCatalog("A", positions: [1, 2, 3]))
        await a.set(issues: ["PLUME-1": startedIssue("PLUME-1", position: 1)])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let mention = try #require(harness.store.mentionIssue(identifier: "PLUME-1"))
        #expect(mention.startedProgress == .quarter)
        let chip = ResolvedMention(mention).state.chipIcon(number: nil)
        #expect(chip.glyph == .linearProgress(.quarter))
        let known = try #require(harness.store.knownIssue(identifier: "PLUME-1"))
        #expect(ReferenceChipIcon.linear(known).glyph == chip.glyph)
    }

    @Test func rankedMentionCandidatesCarryTheResolvedProgress() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(catalog: startedCatalog("A", positions: [1, 2, 3]))
        await a.set(issues: ["PLUME-1": startedIssue("PLUME-1", position: 3, title: "Glyphs everywhere")])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let ranked = await harness.store.mentionCandidates(matching: "glyphs")
        guard case .linear(let issue) = ranked.first?.candidate else {
            Issue.record("expected a Linear candidate, got \(String(describing: ranked.first))")
            return
        }
        #expect(issue.startedProgress == .threeQuarters)
    }

    @Test func aFetchedCatalogIsWrittenToTheCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        _ = try await makeHarness([a], cacheDirectory: directory)

        let data = try Data(contentsOf: directory.appending(path: "catalog-A.json"))
        let catalog = try JSONDecoder().decode(LinearCatalog.self, from: data)
        #expect(catalog.teamKeys == ["PLUME"])
    }

    @Test func anUnknownTeamKeyRefetchesCatalogsAtMostOncePerInterval() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        #expect(await a.catalogCalls == 1)

        harness.store.refreshCatalogIfUnknown(teamKey: "NEW")
        await harness.store.settle()
        harness.store.refreshCatalogIfUnknown(teamKey: "NEW")
        await harness.store.settle()
        harness.store.refreshCatalogIfUnknown(teamKey: "PLUME")
        await harness.store.settle()

        #expect(await a.catalogCalls == 2)
    }

    @Test func linksFoldBranchAndAgentActivityForATab() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let task = TaskStore.createTask(in: ModelContext(container), siblings: [])
        let tab = try #require(task.tabs.first)
        harness.store.replaceActivity(tabID: tab.id, evidence: [
            LinearEvidence(identifier: "PLUME-7", tool: "get_issue", requestedState: nil, subagent: nil, outcome: .succeeded),
        ])

        let links = harness.store.links(for: tab, branches: ["ryanm/plume-102-linear", "other/zzz-1"])

        #expect(links.map(\.identifier) == ["PLUME-102", "PLUME-7"])
        #expect(links.first?.sources == [.branch])
        #expect(links.last?.role == .mentioned)
    }

    @Test func aPullRequestNamesNoIssueOfAWorkspaceItsProjectLeavesOut() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["ENG"])
        let store = try await makeHarness([a, b]).store
        let configuration = ProjectsConfiguration(repositories: [
            "/a": ProjectSettings(linearOrgIDs: ["A"]),
            "/b": ProjectSettings(linearOrgIDs: ["B"]),
            "/none": ProjectSettings(linearOrgIDs: []),
        ])
        func named(in repositories: [String]) -> [String] {
            LinearPullRequestMatcher.adding(
                [.init(branch: "eng-12-fix"), .init(branch: "plume-3-fix")],
                to: [],
                teamKeys: store.teamKeys(forRepositories: repositories, configuration: configuration)
            ).map(\.identifier)
        }

        #expect(named(in: ["/a"]) == ["PLUME-3"])
        #expect(named(in: ["/b"]) == ["ENG-12"])
        #expect(named(in: ["/none"]).isEmpty)
        #expect(named(in: ["/a", "/b"]) == ["ENG-12", "PLUME-3"])
        #expect(named(in: ["/unscoped"]) == ["ENG-12", "PLUME-3"])
        #expect(named(in: []) == ["ENG-12", "PLUME-3"])
    }

    @Test func aTabsLinksIgnoreEveryOtherTab() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        harness.store.replaceActivity(tabID: child.id, evidence: [
            LinearEvidence(identifier: "PLUME-8", tool: "save_issue", requestedState: nil, subagent: nil, outcome: .succeeded),
        ])
        harness.store.replaceMentions(tabID: child.id, identifiers: ["PLUME-9"])
        TaskStore.linkLinearIssue("PLUME-10", to: child)
        let branches = [parent.id: ["main"], child.id: ["ryanm/plume-11-child"]]

        #expect(harness.store.links(for: parent, branches: branches[parent.id]!).isEmpty)
        #expect(Set(harness.store.links(for: child, branches: branches[child.id]!).map(\.identifier))
            == ["PLUME-8", "PLUME-9", "PLUME-10", "PLUME-11"])
        #expect(harness.store.links(for: task) { branches[$0.id] ?? [] }.isEmpty)
    }

    @Test func aTaskWithNoAgentTabResolvesLinksFromItsBranchesAndLegacyPins() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let agent = try #require(task.tabs.first)
        let terminal = TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.closeTab(agent, in: context)
        terminal.branchName = "ryanm/plume-123-foo"
        task.integrationsData = TaskIntegrations(
            linear: LinearTaskLinks(manual: [LinearIssueRef(identifier: "PLUME-7")])
        ).encoded()

        let links = harness.store.links(for: task)

        #expect(Set(links.filter { $0.role == .working }.map(\.identifier)) == ["PLUME-123", "PLUME-7"])
    }

    @Test func aTaskLevelUnlinkInTheLegacyDataDemotesThePin() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        TaskStore.closeTab(try #require(task.tabs.first), in: context)
        task.integrationsData = TaskIntegrations(
            linear: LinearTaskLinks(manual: [LinearIssueRef(identifier: "PLUME-7")], unlinked: ["PLUME-7"])
        ).encoded()

        let links = harness.store.legacyLinks(for: task)

        #expect(links.map(\.role) == [.mentioned])
    }

    @Test func aTasksLinksUnionItsTopLevelTabs() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = try #require(task.tabs.first)
        let second = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        harness.store.replaceMentions(tabID: first.id, identifiers: ["PLUME-1"])
        TaskStore.linkLinearIssue("PLUME-2", to: first)
        TaskStore.linkLinearIssue("PLUME-1", to: second)

        let links = harness.store.links(for: task) { _ in [] }

        #expect(links.map(\.identifier) == ["PLUME-2", "PLUME-1"])
        #expect(links.allSatisfy { $0.role == .working })
        #expect(links.last?.sources == [.manual, .conversation])
    }

    @Test func aTaskLevelUnlinkDemotesOnlyWhereWorking() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        let mentioning = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let quiet = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let onBranch = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        TaskStore.linkLinearIssue("PLUME-5", to: parent)
        onBranch.branchName = "ryanm/plume-5-work"
        harness.store.replaceMentions(tabID: mentioning.id, identifiers: ["PLUME-5"])

        TaskStore.unlinkLinearIssue("plume-5", from: task, linear: harness.store)

        for tab in [parent, onBranch] {
            #expect(TaskStore.linearLinks(for: tab) == LinearTaskLinks(unlinked: ["PLUME-5"]))
            #expect(harness.store.links(for: tab, in: task).map(\.role) == [.mentioned])
        }
        #expect(harness.store.links(for: mentioning, in: task).map(\.role) == [.mentioned])
        #expect(mentioning.integrationsData == nil)
        #expect(quiet.integrationsData == nil)
        #expect(harness.store.links(for: quiet, in: task).isEmpty)
    }

    @Test func aTaskLevelUnlinkWithNothingWorkingLandsOnThePrimaryAgentTab() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let primary = try #require(task.tabs.first)
        let second = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        let child = TaskStore.addChildTab(to: task, parent: primary, in: context)

        TaskStore.unlinkLinearIssue("plume-9", from: task, linear: harness.store)

        #expect(TaskStore.linearLinks(for: primary) == LinearTaskLinks(unlinked: ["PLUME-9"]))
        #expect(second.integrationsData == nil)
        #expect(child.integrationsData == nil)
    }

    @Test func aTaskLevelUnlinkLeavesATabThatNeverLinkedTheIssueUnchanged() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let linked = try #require(task.tabs.first)
        let bystander = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        TaskStore.linkLinearIssue("PLUME-5", to: linked)
        TaskStore.linkLinearIssue("PLUME-6", to: bystander)
        let before = bystander.integrationsData

        TaskStore.unlinkLinearIssue("PLUME-5", from: task, linear: harness.store)

        #expect(bystander.integrationsData == before)
        #expect(TaskStore.linearLinks(for: linked).unlinked == ["PLUME-5"])
    }

    // MARK: Delta sync

    @Test func aSyncUpdatesAWantedIssueWithNoLookup() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1")])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        let renamed = LinearTestFixtures.issue("PLUME-1", title: "Renamed")
        await a.set(issues: ["PLUME-1": renamed])
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1") == .issue(renamed))
        #expect(await a.issueCalls.count == 1)
    }

    @Test func anIssueCreatedAfterNotFoundArrivesThroughTheDelta() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-5"], owner: UUID())
        await harness.store.settle()
        #expect(harness.store.state(for: "PLUME-5") == .notFound)

        let created = LinearTestFixtures.issue("PLUME-5")
        await a.set(issues: ["PLUME-5": created])
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-5") == .issue(created))
        #expect(await a.issueCalls.count == 1)
    }

    @Test func aTrashedIssueIsLookedUpAgainAndBecomesNotFound() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1")])
        let harness = try await makeHarness([a])
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        await a.trash("PLUME-1")
        harness.store.sync()
        await harness.store.settle()

        #expect(harness.store.state(for: "PLUME-1") == .notFound)
        #expect(await a.issueCalls.count == 2)
    }

    @Test func theFirstSyncBackfillsAWindowAndTheNextStartsAtTheCursorLessTheOverlap() async throws {
        let clock = TestClock()
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1")])
        let harness = try await makeHarness([a], now: clock.now)
        let updatedAt = try #require(await a.snapshots["PLUME-1"]?.updatedAt)

        harness.store.sync()
        await harness.store.settle()
        harness.store.sync()
        await harness.store.settle()

        #expect(await a.deltaCalls == [
            clock.now().addingTimeInterval(-LinearSyncCache.backfillWindow),
            updatedAt.addingTimeInterval(-LinearSyncCache.overlap),
        ])
    }

    @Test func aFailingSyncBacksOffBeforeTryingAgain() async throws {
        let clock = TestClock()
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issueError: LinearError.failed("offline"))
        let harness = try await makeHarness([a], now: clock.now)

        harness.store.sync()
        await harness.store.settle()
        harness.store.sync()
        await harness.store.settle()
        #expect(await a.deltaCalls.count == 1)

        clock.advance(LinearStore.initialBackoff + 1)
        harness.store.sync()
        await harness.store.settle()
        #expect(await a.deltaCalls.count == 2)

        clock.advance(LinearStore.initialBackoff + 1)
        harness.store.sync()
        await harness.store.settle()
        #expect(await a.deltaCalls.count == 2)
    }

    @Test func theCacheOutlivesTheStoreSoARelaunchShowsIssuesWithNoLookup() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let issue = LinearTestFixtures.issue("PLUME-1")
        await a.set(issues: ["PLUME-1": issue])
        let harness = try await makeHarness([a], cacheDirectory: directory)
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "issues-A.json").path))

        let relaunched = LinearStore(accounts: harness.accounts, cacheDirectory: directory)
        relaunched.start()
        defer { relaunched.reset() }
        await relaunched.settle()
        relaunched.setWanted(["PLUME-1"], owner: UUID())

        #expect(relaunched.state(for: "PLUME-1") == .issue(issue))
        await relaunched.settle()
        #expect(await a.issueCalls.count == 1)
    }

    @Test func removingAWorkspaceDeletesItsCacheFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        await a.set(issues: ["PLUME-1": LinearTestFixtures.issue("PLUME-1")])
        let harness = try await makeHarness([a], cacheDirectory: directory)
        harness.store.setWanted(["PLUME-1"], owner: UUID())
        await harness.store.settle()

        try harness.accounts.remove(orgID: "A")
        await harness.store.settle()

        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "issues-A.json").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "catalog-A.json").path))
    }

    // MARK: - Mentions

    private func mentionIdentifiers(_ store: LinearStore, _ query: String) async -> [String] {
        await store.mentionCandidates(matching: query).compactMap {
            if case .linear(let issue) = $0.candidate { issue.identifier } else { nil }
        }
    }

    @Test func aSearchHitBecomesAMentionCandidate() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let harness = try await makeHarness([a])
        #expect(await mentionIdentifiers(harness.store, "layout").isEmpty)

        await harness.store.searchIssues("layout")

        #expect(await mentionIdentifiers(harness.store, "layout") == ["DROID-7"])
        #expect(await a.searchCalls.map(\.term) == ["layout"])
    }

    @Test func aBareMentionListsTheViewersOpenIssuesNewestFirst() async throws {
        func issue(_ identifier: String, assignee: String?, done: Bool = false) -> LinearIssue {
            LinearIssue(
                identifier: identifier,
                title: "Work on it",
                url: "https://linear.app/x/issue/\(identifier)",
                stateName: done ? "Done" : "Todo",
                stateType: done ? .completed : .unstarted,
                stateColor: "#e2e2e2",
                assigneeName: assignee,
                teamKey: "DROID"
            )
        }
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(viewerID: "user-Ryan")
        await a.set(issues: ["DROID-1": issue("DROID-1", assignee: "Ryan")])
        await a.set(issues: [
            "DROID-1": issue("DROID-1", assignee: "Ryan"),
            "DROID-2": issue("DROID-2", assignee: "Ryan"),
            "DROID-3": issue("DROID-3", assignee: "Sam"),
            "DROID-4": issue("DROID-4", assignee: nil),
            "DROID-5": issue("DROID-5", assignee: "Ryan", done: true),
        ])
        let harness = try await makeHarness([a])
        await harness.store.searchIssues("work")

        #expect(await mentionIdentifiers(harness.store, "") == ["DROID-2", "DROID-1"])
        #expect(await mentionIdentifiers(harness.store, "work").count == 5)
    }

    @Test func aBareMentionListsNothingBeforeTheViewerIsKnown() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-1": LinearTestFixtures.issue("DROID-1", title: "Work")])
        let harness = try await makeHarness([a])
        await harness.store.searchIssues("work")

        #expect(await mentionIdentifiers(harness.store, "").isEmpty)
    }

    @Test func aTeamPrefixFiltersTheWorkspacesOwningThatTeamAndIsTitleTextElsewhere() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["IOS"])
        let harness = try await makeHarness([a, b])

        await harness.store.searchIssues("dro layout")

        #expect(await a.searchCalls.map(\.teamKeys) == [["DROID"]])
        #expect(await a.searchCalls.map(\.term) == ["layout"])
        #expect(await b.searchCalls.map(\.teamKeys) == [[]])
        #expect(await b.searchCalls.map(\.term) == ["dro layout"])
    }

    @Test func aBlockedOrLowBudgetWorkspaceIsNotSearched() async throws {
        let blocked = FakeLinearWorkspace(orgID: "A", teamKeys: ["PLUME"])
        let low = FakeLinearWorkspace(orgID: "B", teamKeys: ["DROID"])
        let healthy = FakeLinearWorkspace(orgID: "C", teamKeys: ["IOS"])
        await blocked.set(issueError: LinearError.unauthorized)
        await low.set(rateLimit: LinearRateLimit(limit: 1_500, remaining: 100, resetAt: Date().addingTimeInterval(600)))
        let harness = try await makeHarness([blocked, low, healthy])
        harness.store.setWanted(["PLUME-1", "DROID-1"], owner: UUID())
        await harness.store.settle()

        await harness.store.searchIssues("layout")

        #expect(await blocked.searchCalls.isEmpty)
        #expect(await low.searchCalls.isEmpty)
        #expect(await healthy.searchCalls.count == 1)
    }

    @Test func anExactIdentifierMissingFromTheCacheIsLookedUp() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        let b = FakeLinearWorkspace(orgID: "B", teamKeys: ["IOS"])
        await a.set(issues: ["DROID-40": LinearTestFixtures.issue("DROID-40", title: "Old work")])
        let harness = try await makeHarness([a, b])

        await harness.store.searchIssues("droid-40")
        await harness.store.searchIssues("DROID-40")

        #expect(await a.issueCalls == [["DROID-40"]])
        #expect(await a.searchCalls.isEmpty)
        #expect(await b.issueCalls.isEmpty)
        #expect(await mentionIdentifiers(harness.store, "DROID-40") == ["DROID-40"])
    }

    @Test func aKeyChangeDropsASearchInFlight() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let harness = try await makeHarness([a])
        await a.holdIssueFetches()

        let search = Task { await harness.store.searchIssues("layout") }
        for _ in 0..<1_000 where await a.searchCalls.isEmpty { await Task.yield() }
        try await harness.accounts.add(apiKey: "key-A")
        await a.releaseIssueFetches()
        await search.value
        await harness.store.settle()

        #expect(await a.searchCalls.count == 1)
        #expect(await mentionIdentifiers(harness.store, "layout").isEmpty)
    }

    @Test func aRememberedSearchIsNotSentAgainUntilItExpires() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        let clock = TestClock()
        let harness = try await makeHarness([a], now: clock.now)

        await harness.store.searchIssues("layout")
        await harness.store.searchIssues("layout ")
        #expect(await a.searchCalls.count == 1)

        clock.advance(LinearStore.searchMemory + 1)
        await harness.store.searchIssues("layout")
        #expect(await a.searchCalls.count == 2)
    }

    @Test func aSearchArrivingWhileOneIsInFlightRunsAfterIt() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        let harness = try await makeHarness([a])
        await a.holdIssueFetches()

        let first = Task { await harness.store.searchIssues("lay") }
        for _ in 0..<1_000 where await a.searchCalls.isEmpty { await Task.yield() }
        let superseded = Task { await harness.store.searchIssues("layo") }
        let latest = Task { await harness.store.searchIssues("layout") }
        await a.releaseIssueFetches()
        await first.value
        await superseded.value
        await latest.value

        #expect(await a.searchCalls.map(\.term) == ["lay", "layout"])
    }

    @Test func aQueuedSearchReturnsOnlyOnceItsOwnHitsAreIn() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let harness = try await makeHarness([a])
        await a.holdIssueFetches()

        let first = Task { await harness.store.searchIssues("zzz") }
        for _ in 0..<1_000 where await a.searchCalls.isEmpty { await Task.yield() }
        let queued = Task {
            await harness.store.searchIssues("layout")
            return await mentionIdentifiers(harness.store, "layout")
        }
        await a.releaseIssueFetches()
        await first.value

        #expect(await queued.value == ["DROID-7"])
    }

    @Test func aRepeatOfASearchInFlightReturnsOnceItsHitsAreIn() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let harness = try await makeHarness([a])
        await a.holdIssueFetches()

        let first = Task { await harness.store.searchIssues("layout") }
        for _ in 0..<1_000 where await a.searchCalls.isEmpty { await Task.yield() }
        let repeated = Task {
            await harness.store.searchIssues("layout")
            return await mentionIdentifiers(harness.store, "layout")
        }
        await a.releaseIssueFetches()
        await first.value

        #expect(await repeated.value == ["DROID-7"])
        #expect(await a.searchCalls.count == 1)
    }

    @Test func aRateLimitedSearchPausesSearchesButNotTheWorkspace() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        let clock = TestClock()
        let until = clock.now().addingTimeInterval(120)
        await a.set(searchError: LinearError.rateLimited(until: until))
        let harness = try await makeHarness([a], now: clock.now)

        await harness.store.searchIssues("layout")
        #expect(harness.store.accountStatus(orgID: "A") == .connected)

        harness.store.setWanted(["DROID-1"], owner: UUID())
        await harness.store.settle()
        #expect(await a.issueCalls == [["DROID-1"]])

        await a.set(searchError: nil)
        await harness.store.searchIssues("text")
        #expect(await a.searchCalls.count == 1)

        clock.advance(121)
        await harness.store.searchIssues("text")
        #expect(await a.searchCalls.count == 2)
    }

    @Test func anyOtherSearchFailureLeavesTheWorkspaceConnected() async throws {
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(searchError: LinearError.failed("bad query"))
        let harness = try await makeHarness([a])

        await harness.store.searchIssues("layout")
        await harness.store.searchIssues("text")

        #expect(harness.store.accountStatus(orgID: "A") == .connected)
        #expect(await a.searchCalls.count == 2)
    }

    @Test func aSearchThatChangesNothingDoesNotSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let harness = try await makeHarness([a], cacheDirectory: directory)
        let file = directory.appending(path: "issues-A.json")

        await harness.store.searchIssues("layout")
        await harness.store.settle()
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file)

        await harness.store.searchIssues("text")
        await harness.store.settle()

        #expect(await a.searchCalls.count == 2)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aSearchReturningOnlyUnwantedOldIssuesDoesNotSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let later = Date().addingTimeInterval(LinearSyncCache.retention + 86_400)
        let harness = try await makeHarness([a], cacheDirectory: directory, now: { later })
        let file = directory.appending(path: "issues-A.json")
        try? FileManager.default.removeItem(at: file)

        await harness.store.searchIssues("layout")
        await harness.store.settle()

        #expect(await a.searchCalls.count == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aSearchAnsweringBeforeTheDiskCacheLoadsKeepsTheCachedIssues() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "LinearStoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var cached = LinearSyncCache(orgID: "A")
        let old = LinearTestFixtures.snapshot(LinearTestFixtures.issue("DROID-1", title: "Cached work"), updatedAt: Date())
        cached.applyDelta([old], complete: true, queriedFrom: Date().addingTimeInterval(-60))
        let disk = LinearCacheDisk(directory: directory)
        await disk.save(cached, sequence: 0)

        let a = FakeLinearWorkspace(orgID: "A", teamKeys: ["DROID"])
        await a.set(issues: ["DROID-7": LinearTestFixtures.issue("DROID-7", title: "Fix the text layout")])
        let harness = try await makeHarness([a], cacheDirectory: directory)

        await harness.store.searchIssues("layout")
        await harness.store.settle()

        let saved = try #require(await LinearCacheDisk(directory: directory).loadIssues(orgID: "A"))
        #expect(saved.cursor == cached.cursor)
        #expect(saved.issue(identifier: "DROID-1") != nil)
        #expect(saved.issue(identifier: "DROID-7") != nil)
    }
}

/// A settable clock for `LinearStore`'s `now`.
@MainActor
private final class TestClock {
    private var current = Date(timeIntervalSince1970: 1_700_000_000)

    var now: () -> Date { { [unowned self] in current } }

    func advance(_ interval: TimeInterval) {
        current = current.addingTimeInterval(interval)
    }
}
