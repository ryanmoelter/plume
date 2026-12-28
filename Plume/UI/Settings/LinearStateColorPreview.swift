import SwiftUI

/// Every workflow state of every connected workspace, drawn in Linear's color
/// and then as Plume maps it.
struct LinearStateColorPreview: View {
    @State private var store = LinearStore.shared
    @State private var settings = AppSettings.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.s) {
                if store.accounts.accounts.isEmpty {
                    Text("No workspaces connected").foregroundStyle(.secondary)
                }
                ForEach(store.accounts.accounts) { account in
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text(account.orgName)
                            .font(.title3.weight(.semibold))
                            .padding(.top, account == store.accounts.accounts.first ? 0 : Spacing.xs)
                        if let catalog = store.catalog(orgID: account.orgID) {
                            ForEach(LinearStateGroups(catalog: catalog).sections) { section in
                                SectionView(section: section, strategy: settings.linearStateColors)
                            }
                        } else {
                            Text("No teams fetched yet").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 250)
        .frame(maxHeight: 480)
        .fixedSize(horizontal: false, vertical: true)
        .plumeTheme(bodySize: NSFont.systemFontSize, setsAmbientFont: false)
    }
}

private struct SectionView: View, ThemedView {
    @Environment(\.theme) var theme

    let section: LinearStateGroups.Section
    let strategy: LinearStateColorStrategy

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            switch section.kind {
            case .onlyTeam: EmptyView()
            case .sharedByTeams: heading("Multiple teams", nil)
            case .team(let team): heading(team.name, team.key)
            }
            ForEach(section.entries) { entry in
                HStack(spacing: Spacing.xs) {
                    Group {
                        if isMapped(entry.state) {
                            LinearIssueGlyph(
                                stateType: entry.state.type,
                                progress: entry.startedProgress,
                                colorHex: entry.state.color,
                                strategy: nil
                            )
                                .frame(width: 16)
                                .help("Linear's color")
                            Image(systemName: "arrow.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else {
                            Color.clear.frame(width: 16, height: 1)
                            Image(systemName: "arrow.right").font(.caption).hidden()
                        }
                    }
                    LinearIssueGlyph(
                        stateType: entry.state.type,
                        progress: entry.startedProgress,
                        colorHex: entry.state.color,
                        strategy: strategy
                    )
                        .frame(width: 16)
                    Text(entry.state.name)
                }
                .font(.callout)
            }
        }
    }

    /// Whether the mapping visibly changes Linear's color.
    private func isMapped(_ state: LinearWorkflowState) -> Bool {
        let original = LinearIssueGlyph.rgb(for: state.color, strategy: nil, in: colors)
        guard let mapped = LinearIssueGlyph.rgb(for: state.color, strategy: strategy, in: colors), let original else { return true }
        let tolerance = 1.5 / 255
        return abs(mapped.red - original.red) > tolerance
            || abs(mapped.green - original.green) > tolerance
            || abs(mapped.blue - original.blue) > tolerance
    }

    private func heading(_ title: String, _ key: String?) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(title).fontWeight(.semibold)
            if let key { Text(key).foregroundStyle(.secondary) }
        }
        .font(.callout)
    }
}
