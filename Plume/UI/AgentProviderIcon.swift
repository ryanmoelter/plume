import SwiftUI

struct AgentProviderIcon: View {
    let provider: AgentProviderKind
    var size: CGFloat = 14

    static func hasMixedProviders(in tasks: [WorkTask]) -> Bool {
        var providers: Set<AgentProviderKind> = []
        for task in tasks where !task.isArchived {
            for tab in task.liveTabs where tab.kind == .agent {
                providers.insert(tab.provider)
                if providers.count > 1 { return true }
            }
        }
        return false
    }

    var body: some View {
        Image(provider.assetName)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel(provider.displayName)
    }
}
