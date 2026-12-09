import Observation
import SwiftUI

/// Which folded runs of a tab's stack the user has opened. Per tab and in
/// memory: a fold is a reading aid, not a preference.
@MainActor
@Observable
final class StackFoldExpansion {
    static let shared = StackFoldExpansion()

    private var expanded: [UUID: Set<String>] = [:]

    func expandedFolds(for tabID: UUID) -> Set<String> {
        expanded[tabID] ?? []
    }

    func expand(_ fold: String, for tabID: UUID) {
        expanded[tabID, default: []].insert(fold)
    }

    func forget(tabID: UUID) {
        expanded[tabID] = nil
    }
}

/// The stack the tab's branch belongs to, as an indented tree. Clicking a
/// branch with a pull request opens it.
struct StackSection: View, ThemedView {
    @Environment(\.theme) var theme

    let stack: InfoPaneFacts.StackFacts
    let tabID: UUID

    @State private var settings = AppSettings.shared
    @State private var folds = StackFoldExpansion.shared

    static let symbol = "square.stack.3d.up"
    static let restackSymbol = "arrow.triangle.2.circlepath"
    static let behindTrunkSymbol = "arrow.down.to.line"
    static let indentPerLevel: CGFloat = 10
    /// Deeper branches stop indenting, so a tall stack keeps room for names.
    static let maximumIndentLevel = 6

    var body: some View {
        let isExpanded = settings.infoPaneStackExpanded
        InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: "Stack",
                icon: .symbol(Self.symbol),
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneStackToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { settings.infoPaneStackExpanded.toggle() }
            } accessory: {
                InfoPaneHeaderCount(count: stack.count)
                if !isExpanded, stack.needsRestackCount > 0 {
                    Image(systemName: Self.restackSymbol)
                        .foregroundStyle(colors.attention)
                        .help(restackHelp(count: stack.needsRestackCount))
                }
            }
        } rows: {
            if isExpanded {
                ForEach(stack.items(expandedFolds: folds.expandedFolds(for: tabID))) { item in
                    switch item {
                    case .branch(let row):
                        StackBranchRow(row: row, trunk: stack.trunk, forge: stack.forge)
                    case .fold(let rows):
                        foldRow(rows, needsRestack: item.needsRestack, isBehindTrunk: item.isBehindTrunk)
                    }
                }
            }
        }
    }

    private func foldRow(_ rows: [InfoPaneFacts.StackFacts.Row], needsRestack: Bool, isBehindTrunk: Bool) -> some View {
        let first = rows.first?.name ?? ""
        let expand = {
            withAnimation(InfoPaneLayout.sectionAnimation) { folds.expand(first, for: tabID) }
        }
        return Button(action: expand) {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon { Image(systemName: "ellipsis").foregroundStyle(colors.selection) }
                Text("\(rows.count) more")
                    .emphasis(.subtle)
                    .padding(.leading, Self.indent(depth: rows.map(\.depth).min() ?? 0))
                Spacer(minLength: 4)
                if needsRestack {
                    Image(systemName: Self.restackSymbol)
                        .foregroundStyle(colors.attention)
                        .help(restackHelp(count: rows.count { $0.needsRestack }))
                }
                if isBehindTrunk {
                    Image(systemName: Self.behindTrunkSymbol)
                        .emphasis(.subtle)
                        .help("Behind \(stack.trunk)")
                }
                LinkOpenIcon()
                    .frame(width: InfoPaneLayout.iconColumnWidth)
                    .hidden()
            }
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help(rows.map(\.name).joined(separator: "\n"))
        .plumeID(
            AccessibilityID.infoPaneStackFoldRow,
            label: first,
            value: ([String(rows.count)] + (needsRestack ? ["restack"] : []) + (isBehindTrunk ? ["behind"] : []))
                .joined(separator: " "),
            invoke: expand
        )
    }

    private func restackHelp(count: Int) -> String {
        count == 1 ? "1 branch needs a restack" : "\(count) branches need a restack"
    }

    static func indent(depth: Int) -> CGFloat {
        CGFloat(min(depth, maximumIndentLevel)) * indentPerLevel
    }
}

/// One branch of the stack: its pull request's state in the icon column, the
/// name indented by depth, and markers for what needs doing.
private struct StackBranchRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatLinkDirectory) private var linkDirectory

    let row: InfoPaneFacts.StackFacts.Row
    let trunk: String
    let forge: ForgeKind

    var body: some View {
        if let url = row.url {
            let open = { ChatLinkOpener.open(.web(url), directory: linkDirectory) }
            Button(action: open) { content(opens: true) }
                .buttonStyle(InfoPaneRowButtonStyle())
                .help(help)
                .plumeID(AccessibilityID.infoPaneStackRow, label: row.name, value: value, invoke: open)
        } else {
            content(opens: false)
                .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                .help(help)
                .plumeID(AccessibilityID.infoPaneStackRow, label: row.name, value: value)
                .disabled(true)
        }
    }

    private func content(opens: Bool) -> some View {
        HStack(spacing: InfoPaneLayout.columnSpacing) {
            InfoPaneIcon { glyph }
            Text(row.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .fontWeight(row.isCurrent ? .semibold : nil)
                .emphasis(row.isCurrent ? .primary : .secondary)
                .padding(.leading, StackSection.indent(depth: row.depth))
            Spacer(minLength: 4)
            if row.needsRestack {
                Image(systemName: StackSection.restackSymbol)
                    .foregroundStyle(colors.attention)
                    .help("Needs a restack: a branch below it moved. Run plume stack restack to rebase it.")
            }
            if row.isBehindTrunk {
                Image(systemName: StackSection.behindTrunkSymbol)
                    .emphasis(.subtle)
                    .help("Behind \(trunk)")
            }
            if let pullRequest = row.pullRequest {
                Text(forge.requestNumberLabel(pullRequest.number))
                    .emphasis(.subtle)
                    .fixedSize()
            }
            LinkOpenIcon()
                .frame(width: InfoPaneLayout.iconColumnWidth)
                .opacity(opens ? 1 : 0)
        }
    }

    @ViewBuilder
    private var glyph: some View {
        if let pullRequest = row.pullRequest {
            PullRequestGlyphImage(glyph: PullRequestRowContent.leadingWithoutChecks(PullRequestSummary(pullRequest)))
        } else {
            Image(systemName: "arrow.triangle.branch")
                .emphasis(.subtle)
        }
    }

    private var stateWord: String? {
        guard let pullRequest = row.pullRequest else { return nil }
        switch pullRequest.state {
        case .open: return pullRequest.isDraft ? "draft" : "open"
        case .merged: return "merged"
        case .closed: return "closed"
        }
    }

    private var help: String {
        var lines = [row.isCurrent ? "\(row.name) (this branch)" : row.name]
        if let pullRequest = row.pullRequest, let stateWord {
            lines.append("\(forge.requestNumberLabel(pullRequest.number)) \(stateWord)"
                + (pullRequest.title.map { ": \($0)" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    /// What a driver reads back: `current`, the pull request and its state,
    /// and `restack` and `behind` when they apply.
    private var value: String {
        var words: [String] = []
        if row.isCurrent { words.append("current") }
        if let pullRequest = row.pullRequest, let stateWord {
            words.append("\(forge.requestNumberLabel(pullRequest.number)) \(stateWord)")
        } else {
            words.append("no-pr")
        }
        if row.needsRestack { words.append("restack") }
        if row.isBehindTrunk { words.append("behind") }
        return words.joined(separator: " ")
    }
}
