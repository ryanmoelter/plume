import AppKit
import Testing
@testable import Plume

@MainActor struct ModelMenuTests {
    @Test(arguments: [Set<AgentProviderKind>(), [.claudeCode], [.codex], [.antigravity]])
    func missingCLIsReplaceModelsWithDownloadLinks(installed: Set<AgentProviderKind>) throws {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let state = ComposerSettings(session: nil, tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus))
        let suite = "ModelMenuTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try #require(ScratchDefaults.make(suiteName: suite)))
        defer { ScratchDefaults.remove(suite) }
        for provider in installed { settings.dismissMissingProvider(provider) }
        var opened: [URL] = []
        let menu = ModelMenu.make(state: state, installed: installed, settings: settings, openURL: { opened.append($0) }) { _ in
            Issue.record("Missing CLI must not offer a custom model")
        }
        #expect(settings.dismissedMissingProviders.isEmpty)
        for (provider, model, download) in [
            (AgentProviderKind.claudeCode, "Opus", "Download Claude Code…"),
            (.codex, "Astra", "Download Codex…"),
            (.antigravity, "Gemini Neon", "Download Antigravity…"),
        ] {
            #expect(menu.items.contains { $0.title == model } == installed.contains(provider))
            if !installed.contains(provider) {
                let index = try #require(menu.items.firstIndex { $0.title == download })
                menu.performActionForItem(at: index)
            }
        }
        #expect(opened.count == AgentProviderKind.allCases.count - installed.count)
        #expect(opened.allSatisfy { $0.scheme == "https" })
        #expect(tab.provider == .claudeCode)
        #expect(tab.model == nil)
        #expect(menu.items.filter { $0.submenu != nil }.count == installed.count)
    }

    @Test func providerHeadersHaveVisibleLogosAndModelRowsHaveNone() throws {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let state = ComposerSettings(session: nil, tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus))
        let suite = "ModelMenuTests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try #require(ScratchDefaults.make(suiteName: suite)))
        defer { ScratchDefaults.remove(suite) }
        settings.dismissMissingProvider(.codex)
        let menu = ModelMenu.make(state: state, installed: Set(AgentProviderKind.allCases), settings: settings) { _ in }
        #expect(settings.dismissedMissingProviders.isEmpty)
        let headers = menu.items.filter(\.isSectionHeader)
        #expect(headers.map(\.title) == ["Claude", "Codex (Beta)", "Antigravity (Beta)"])
        for header in headers {
            let image = try #require(header.image)
            #expect(image.isValid)
            if #available(macOS 27.0, *) { #expect(header.preferredImageVisibility == .visible) }
        }
        #expect(menu.items.filter { !$0.isSectionHeader }.allSatisfy { $0.image == nil })
        let astra = try #require(menu.items.firstIndex { $0.title == "Astra" })
        menu.performActionForItem(at: astra)
        #expect(tab.provider == .codex)
        #expect(tab.model?.id == "gpt-6-astra")
        let geminiNeon = try #require(menu.items.firstIndex { $0.title == "Gemini Neon" })
        menu.performActionForItem(at: geminiNeon)
        #expect(tab.provider == .antigravity)
        #expect(tab.model?.id == "gemini-4-neon")
        let claudeDefault = try #require(menu.items.firstIndex { $0.title == "Default (Opus)" })
        menu.performActionForItem(at: claudeDefault)
        #expect(tab.provider == .claudeCode)
        #expect(tab.model == nil)
    }

    @Test(arguments: AgentProviderKind.allCases)
    func dismissalPersistsUntilCLIIsDetected(provider: AgentProviderKind) throws {
        let suite = "ModelMenuTests.\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        defer { ScratchDefaults.remove(suite) }
        let settings = AppSettings(defaults: defaults)
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let state = ComposerSettings(session: nil, tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus))
        let allProviders = Set(AgentProviderKind.allCases)
        let others = allProviders.subtracting([provider])
        let first = ModelMenu.make(state: state, installed: others, settings: settings) { _ in }
        let dismiss = try #require(first.items.firstIndex { $0.title == "Dismiss" })
        first.performActionForItem(at: dismiss)
        #expect(settings.dismissedMissingProviders == [provider])
        let reloaded = AppSettings(defaults: defaults)
        let hidden = ModelMenu.make(state: state, installed: others, settings: reloaded) { _ in }
        #expect(!hidden.items.contains { $0.title == AgentCLIInstallation.downloadTitle(for: provider) })
        #expect(hidden.items.filter(\.isSectionHeader).count == others.count)
        #expect(!hidden.items.first!.isSeparatorItem)
        let installed = ModelMenu.make(state: state, installed: allProviders, settings: reloaded) { _ in }
        #expect(installed.items.filter(\.isSectionHeader).count == allProviders.count)
        #expect(reloaded.dismissedMissingProviders.isEmpty)
        // A later uninstall restores the installation offer.
        let removed = ModelMenu.make(state: state, installed: others, settings: reloaded) { _ in }
        #expect(removed.items.contains { $0.title == AgentCLIInstallation.downloadTitle(for: provider) })
    }

    @Test func dismissingAllProvidersKeepsSettingsReachable() throws {
        let suite = "ModelMenuTests.\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        defer { ScratchDefaults.remove(suite) }
        let settings = AppSettings(defaults: defaults)
        for provider in AgentProviderKind.allCases {
            settings.dismissMissingProvider(provider)
        }
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let state = ComposerSettings(session: nil, tab: tab,
            defaults: .init(permissionMode: .auto, effort: .medium, model: .opus))
        var openedSettings = false
        let menu = ModelMenu.make(state: state, installed: [], settings: settings,
                                  onOpenSettings: { openedSettings = true }) { _ in }
        #expect(menu.items.count == 1)
        #expect(menu.items[0].title == "Install a CLI in Settings…")
        menu.performActionForItem(at: 0)
        #expect(openedSettings)
    }

}
