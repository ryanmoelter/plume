import SwiftUI

struct AgentUpdatesPanel: View {
    let updates: AgentCLIUpdates

    private var providers: [AgentProviderKind] {
        AgentProviderKind.allCases.filter { provider in
            guard let state = updates.states[provider] else { return false }
            return state.release != nil || state.error != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Agent Updates")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            ForEach(providers) { provider in
                Divider()
                AgentCLIUpdateRow(
                    provider: provider,
                    title: provider.displayName,
                    state: updates.states[provider],
                    idPrefix: "sidebar-agent-cli",
                    onUpdate: { updates.update(provider) }
                )
            }
        }
        .padding(Spacing.s)
        .frame(width: 340)
        .plumeID(AccessibilityID.sidebarAgentUpdatesPanel)
    }
}
