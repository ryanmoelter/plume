import Foundation

nonisolated enum AgentCLIInstallation {
    static func installedProviders() -> Set<AgentProviderKind> {
        var installed = Set<AgentProviderKind>()
        for provider in AgentProviderKind.allCases {
            if ClaudeCLILocator.isAvailable(commandName: provider.cliCommand, refresh: true) {
                installed.insert(provider)
            }
        }
        #if DEBUG
        if FakeACPBackend.isEnabled {
            installed.insert(.antigravity)
        }
        #endif
        return installed
    }

    /// UI-only overrides leave command lookup and running sessions untouched.
    @MainActor static func displayedProviders(_ detected: Set<AgentProviderKind>) -> Set<AgentProviderKind> {
        #if DEBUG
        return AgentInstallationDebug.shared.applying(to: detected)
        #else
        return detected
        #endif
    }

    static func downloadTitle(for provider: AgentProviderKind) -> String {
        switch provider {
        case .claudeCode: "Download Claude Code…"
        case .codex: "Download Codex…"
        case .antigravity: "Download Antigravity…"
        }
    }

    static func downloadURL(for provider: AgentProviderKind) -> URL {
        switch provider {
        case .claudeCode: URL(string: "https://code.claude.com/docs/en/overview")!
        case .codex: URL(string: "https://learn.chatgpt.com/docs/codex/cli")!
        case .antigravity: URL(string: "https://antigravity.google/docs/cli/reference")!
        }
    }
}
