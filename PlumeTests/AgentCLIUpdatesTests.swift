import Testing
@testable import Plume

@MainActor
struct AgentCLIUpdatesTests {
    @Test func versionPrecedence() {
        #expect(isOutdated("1.9.9", comparedTo: "1.10.0"))
        #expect(isOutdated("0.999999999999999999999.0", comparedTo: "0.1000000000000000000000.0"))
        #expect(isOutdated("v1.0.0-alpha", comparedTo: "1.0.0-alpha.1"))
        #expect(isOutdated("1.0.0-alpha.2", comparedTo: "1.0.0-alpha.10"))
        #expect(isOutdated("1.0.0-rc.1", comparedTo: "1.0.0"))
        #expect(isOutdated("1.0.0-1", comparedTo: "1.0.0-alpha"))
        #expect(!isOutdated("1.0.0+build.5", comparedTo: "1.0.0+build.6"))
        #expect(!isOutdated("1.0.1", comparedTo: "1.0.0"))
        #expect(!isOutdated("1.0.0-01", comparedTo: "1.0.0"))
        #expect(!isOutdated("unknown", comparedTo: "1.0.0"))
        #expect(!isOutdated("1.0.0", comparedTo: "latest"))
    }

    @Test func startupChecksInstalledProvidersOnce() async {
        let backend = ControlledUpdates()
        let store = AgentCLIUpdates(backend: backend) { [.codex] }

        store.start()
        store.start()
        await store.refreshTask?.value

        #expect(await backend.checkedProviders == [.codex])
        #expect(Set(store.states.keys) == [.codex])
        #expect(store.pendingCount == 1)
    }

    @Test func refreshChecksProvidersConcurrentlyAndCoalescesOverlappingRequests() async {
        let backend = ControlledUpdates(blockedProvider: .claudeCode)
        let store = AgentCLIUpdates(backend: backend) { [.claudeCode, .codex] }

        store.refresh()
        await backend.waitForChecks(2)
        #expect(store.isChecking)
        #expect(store.states[.claudeCode]?.isChecking == true)

        store.refresh()
        await backend.releaseCheck()
        await store.refreshTask?.value

        #expect(!store.isChecking)
        #expect(await backend.checkedProviders.count == 2)
        #expect(store.pendingCount == 2)
        #expect(await backend.updatedProviders.isEmpty)
    }

    @Test func refreshDropsAnUninstalledProvider() async {
        let backend = FakeAgentCLIUpdates(scenario: .mixed)
        @MainActor final class Installations {
            var providers: Set<AgentProviderKind> = [.claudeCode, .codex]
        }
        let available = Installations()
        let store = AgentCLIUpdates(backend: backend) { available.providers }

        store.refresh()
        await store.refreshTask?.value
        #expect(store.pendingCount == 2)

        available.providers = [.codex]
        store.refresh()
        await store.refreshTask?.value

        #expect(store.states[.claudeCode] == nil)
        #expect(store.pendingCount == 1)
    }

    @Test func failedCheckKeepsThePreviousRelease() async {
        let backend = FakeAgentCLIUpdates(scenario: .mixed)
        let store = AgentCLIUpdates(backend: backend) { [.codex] }
        store.refresh()
        await store.refreshTask?.value
        let original = store.states[.codex]?.release

        await backend.failNextCheck(for: .codex)
        store.refresh()
        await store.refreshTask?.value

        #expect(store.states[.codex]?.release == original)
        #expect(store.states[.codex]?.error == "Could not reach the release service.")
        #expect(store.states[.codex]?.isUpdateFailure == false)
        #expect(store.pendingCount == 1)

        store.refresh()
        await store.refreshTask?.value
        #expect(store.states[.codex]?.error == nil)
    }

    @Test(arguments: [false, true])
    func failedUpdateRemainsPendingAndCanBeRetried(refreshBeforeRetry: Bool) async {
        let backend = FakeAgentCLIUpdates(scenario: .failure)
        let store = AgentCLIUpdates(backend: backend) { Set(AgentProviderKind.allCases) }
        store.refresh()
        await store.refreshTask?.value

        store.update(.claudeCode)
        #expect(store.states[.claudeCode]?.isUpdating == true)
        await store.updateTasks[.claudeCode]?.value

        #expect(store.states[.claudeCode]?.error == "The update command exited with status 1.")
        #expect(store.states[.claudeCode]?.isUpdateFailure == true)
        #expect(store.states[.claudeCode]?.release?.installed == "2.1.1")
        #expect(store.pendingCount == 2)

        if refreshBeforeRetry {
            await backend.failNextCheck(for: .claudeCode)
            store.refresh()
            await store.refreshTask?.value
            #expect(store.states[.claudeCode]?.error == "Could not reach the release service.")
            #expect(store.states[.claudeCode]?.isUpdateFailure == false)
        }

        store.update(.claudeCode)
        await store.updateTasks[.claudeCode]?.value

        #expect(store.states[.claudeCode]?.error == nil)
        #expect(store.states[.claudeCode]?.isUpdateFailure == false)
        #expect(store.states[.claudeCode]?.release?.installed == "2.1.2")
        #expect(store.states[.claudeCode]?.isUpdating == false)
        #expect(store.pendingCount == 1)
    }

    @Test(arguments: [true, false])
    func retryingFailedVerificationDoesNotReinstall(retryFromUpdate: Bool) async {
        let backend = ControlledUpdates(failVerificationAfterUpdate: true)
        let store = AgentCLIUpdates(backend: backend) { [.codex] }
        store.refresh()
        await store.refreshTask?.value

        store.update(.codex)
        await store.updateTasks[.codex]?.value

        #expect(store.states[.codex]?.needsVerification == true)
        #expect(store.states[.codex]?.isUpdateFailure == false)
        #expect(store.states[.codex]?.error != nil)
        #expect(store.states[.codex]?.release?.installed == "1.0.0")
        #expect(store.pendingCount == 1)

        if retryFromUpdate {
            store.update(.codex)
            #expect(store.states[.codex]?.isUpdating == true)
            await store.updateTasks[.codex]?.value
        } else {
            store.refresh()
            await store.refreshTask?.value
        }

        #expect(await backend.checkedProviders == [.codex, .codex, .codex])
        #expect(await backend.updatedProviders == [.codex])
        #expect(store.states[.codex]?.needsVerification == false)
        #expect(store.states[.codex]?.error == nil)
        #expect(store.states[.codex]?.release?.installed == "1.1.0")
        #expect(store.pendingCount == 0)
    }

    @Test func unchangedInstallReportsFailureAfterRecheck() async {
        let backend = ControlledUpdates()
        let store = AgentCLIUpdates(backend: backend) { [.codex] }
        store.refresh()
        await store.refreshTask?.value

        store.update(.codex)
        store.update(.codex)
        await store.updateTasks[.codex]?.value

        #expect(await backend.checkedProviders == [.codex, .codex])
        #expect(await backend.updatedProviders == [.codex])
        #expect(store.states[.codex]?.error == "Version 1.0.0 is still installed after the update.")
        #expect(store.states[.codex]?.isUpdateFailure == true)
        #expect(store.pendingCount == 1)
    }

    @Test func manualAndCurrentReleasesNeverStartAnUpdate() async {
        let backend = FakeAgentCLIUpdates(scenario: .manual)
        let store = AgentCLIUpdates(backend: backend) { Set(AgentProviderKind.allCases) }
        store.refresh()
        await store.refreshTask?.value

        for provider in AgentProviderKind.allCases { store.update(provider) }

        #expect(store.updateTasks.isEmpty)
        #expect(store.states[.codex]?.release?.action == .manual(command: "brew upgrade --cask codex"))
        #expect(store.states[.antigravity]?.release?.action == .manual(command: nil))
        #expect(store.pendingCount == 2)
    }

    @Test func offlineScenarioRecoversWhenRefreshed() async {
        let backend = FakeAgentCLIUpdates(scenario: .offline)
        let store = AgentCLIUpdates(backend: backend) { Set(AgentProviderKind.allCases) }

        store.refresh()
        await store.refreshTask?.value
        #expect(store.states.count == AgentProviderKind.allCases.count)
        #expect(store.states.values.allSatisfy { $0.release == nil && $0.error != nil })
        #expect(store.pendingCount == 0)

        store.refresh()
        await store.refreshTask?.value
        #expect(store.states.values.allSatisfy { $0.release != nil && $0.error == nil })
        #expect(store.pendingCount == 2)
    }

    @Test func currentScenarioHasNoAvailableUpdates() async {
        let store = AgentCLIUpdates(backend: FakeAgentCLIUpdates(scenario: .current)) {
            Set(AgentProviderKind.allCases)
        }

        store.refresh()
        await store.refreshTask?.value

        #expect(store.states.values.allSatisfy { $0.release != nil && $0.error == nil })
        #expect(store.pendingCount == 0)
    }

    private func isOutdated(_ installed: String, comparedTo latest: String) -> Bool {
        AgentCLIRelease(installed: installed, latest: latest, action: .manual(command: nil)).isOutdated
    }
}

private actor ControlledUpdates: AgentCLIUpdating {
    private enum CheckFailure: Error { case offline }

    private let blockedProvider: AgentProviderKind?
    private let failVerificationAfterUpdate: Bool
    private var installed = "1.0.0"
    private var failNextCheck = false
    private(set) var checkedProviders: [AgentProviderKind] = []
    private(set) var updatedProviders: [AgentProviderKind] = []
    private var checkRelease: CheckedContinuation<Void, Never>?
    private var checkWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    init(blockedProvider: AgentProviderKind? = nil, failVerificationAfterUpdate: Bool = false) {
        self.blockedProvider = blockedProvider
        self.failVerificationAfterUpdate = failVerificationAfterUpdate
    }

    func check(_ provider: AgentProviderKind) async throws -> AgentCLIRelease {
        checkedProviders.append(provider)
        if let waiter = checkWaiter, checkedProviders.count >= waiter.count {
            checkWaiter = nil
            waiter.continuation.resume()
        }
        if provider == blockedProvider {
            await withCheckedContinuation { checkRelease = $0 }
        }
        if failNextCheck {
            failNextCheck = false
            throw CheckFailure.offline
        }
        return .init(installed: installed, latest: "1.1.0", action: .automatic(
            executable: "/fake/bin/\(provider.cliCommand)", arguments: ["update"]
        ))
    }

    func update(_ provider: AgentProviderKind, release: AgentCLIRelease) async throws {
        updatedProviders.append(provider)
        if failVerificationAfterUpdate {
            installed = release.latest
            failNextCheck = true
        }
    }

    func waitForChecks(_ count: Int) async {
        if checkedProviders.count >= count { return }
        await withCheckedContinuation { checkWaiter = (count, $0) }
    }

    func releaseCheck() {
        checkRelease?.resume()
        checkRelease = nil
    }
}
