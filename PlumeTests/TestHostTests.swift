import Foundation
import Testing

@testable import Plume

/// The test host opens Plume's own window, whose composer refreshes every
/// provider's model list. Nothing in it may start the developer's own CLIs.
@MainActor
struct TestHostTests {
    @Test func aTestHostProbesNoRealCLI() {
        let (acp, codex) = (ACPClient.debugClientFactory, CodexAppServerClient.debugClientFactory)
        defer {
            ACPClient.debugClientFactory = acp
            CodexAppServerClient.debugClientFactory = codex
        }
        ACPClient.debugClientFactory = nil
        CodexAppServerClient.debugClientFactory = nil

        #expect(ACPClient.makeProbeClient() == nil)
        #expect(CodexAppServerClient.makeProbeClient() == nil)
        #expect(ClaudeModelCatalogStore.liveDiscover == nil)
    }

    @Test func aTestHostChecksNoRealCLIForUpdates() async {
        let updates = AgentCLIUpdates.shared
        updates.refresh()
        await updates.refreshTask?.value
        #expect(updates.states.isEmpty)
    }

    @Test func aClaudeCatalogComesFromAnInjectedProbe() async {
        var asked: [String] = []
        let store = ClaudeModelCatalogStore(discover: { directory, _ in
            asked.append(directory)
            return ClaudeModelCatalog(payload: ["models": .array([])])
        })
        await store.refresh(in: "/work")
        #expect(asked == ["/work"])
        #expect(store.catalog(in: "/work") != nil)
    }

    @Test func aCodexCatalogComesFromAnInjectedClient() {
        let previous = CodexAppServerClient.debugClientFactory
        defer { CodexAppServerClient.debugClientFactory = previous }
        let fake = CodexAppServerClient { _ in true }
        CodexAppServerClient.debugClientFactory = { fake }

        #expect(CodexAppServerClient.makeProbeClient() === fake)
        #expect(CodexAppServerClient.sharedSessionClient() === fake)
    }
}
