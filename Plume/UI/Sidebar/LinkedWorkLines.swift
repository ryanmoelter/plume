import SwiftUI

/// A chip in a sidebar line. It only shows: a click on it is a click on
/// the row, so it keeps the row's one target.
private struct SidebarChipStyle: ViewModifier, ThemedView {
    @Environment(\.theme) var theme

    func body(content: Content) -> some View {
        content
            .font(.caption)
            .imageScale(.small)
            .padding(.horizontal, 4)
            .background(colors.surfaceTint, in: .capsule)
            .fixedSize()
    }
}

/// Chips past `SidebarLinkedWork.chipLimit` fold into a count, so a line
/// stays one line.
private struct ChipsOverflow: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(verbatim: "+\(count)")
                .font(.caption)
                .emphasis(.subtle)
                .fixedSize()
        }
    }
}

/// An issue's pull requests, on its line.
struct SidebarRequestChips: View {
    let requests: [InfoPanePullRequestItem]
    /// The issue they sit on, which tells a driver their repeats apart.
    let issue: String

    var body: some View {
        let shown = SidebarLinkedWork.chips(requests)
        ForEach(shown.chips) { item in
            RequestChipContent(model: LinkedRequestChip.Model(item, menuEntries: [], expands: false))
                .modifier(SidebarChipStyle())
                .help(LinkedRequestChip.Model(item, menuEntries: [], expands: false).help)
                .plumeID(
                    AccessibilityID.taskRequestChip,
                    label: "\(item.numberLabel) on \(issue)",
                    value: item.summary.map(PullRequestRowContent.accessibilityText) ?? "loading"
                )
        }
        ChipsOverflow(count: shown.hiddenCount)
    }
}

/// A flipped pull request's issues, on its line.
struct SidebarIssueChips: View {
    let issues: [InfoPaneFacts.LinearIssueFacts]
    let requestLabel: String

    var body: some View {
        let shown = SidebarLinkedWork.chips(issues)
        ForEach(shown.chips) { issue in
            IssueChipContent(issue: issue)
                .modifier(SidebarChipStyle())
                .help(issue.title.map { "\(issue.identifier) \($0)" } ?? issue.identifier)
                .plumeID(
                    AccessibilityID.taskIssueChip,
                    label: LinkedIssueChip.label(issue.identifier, under: requestLabel),
                    value: issue.statusWord ?? issue.stateName ?? ""
                )
        }
        ChipsOverflow(count: shown.hiddenCount)
    }
}

/// A pull request with a line of its own: one that names several issues,
/// with them as chips, or a stack's.
struct LinkedPullRequestLine: View {
    let item: InfoPanePullRequestItem
    let issues: [InfoPaneFacts.LinearIssueFacts]
    let inStack: Bool
    var owner: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let summary = item.summary {
                PullRequestLine(summary: summary, titleKey: item.id, forge: item.forge ?? .github)
            } else {
                ForgeMarkCell(forge: item.forge ?? .github)
                PinnedPullRequestOverflowLine.symbol
                Text(verbatim: item.numberLabel)
                    .font(.caption)
                    .emphasis(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            SidebarIssueChips(issues: issues, requestLabel: item.numberLabel)
        }
        .animation(AgentGroupBar.fade, value: issues.map(\.id))
        .help(item.url?.absoluteString ?? "")
        .plumeID(
            AccessibilityID.taskLinkedPullRequestLine,
            label: owner.map { "\(item.numberLabel) · \($0)" } ?? item.numberLabel,
            value: ((issues.isEmpty ? [] : ["issues: " + issues.map(\.identifier).joined(separator: ", ")])
                + (inStack ? ["stack"] : [])
                + (owner.map { ["agent: \($0)"] } ?? [])).joined(separator: "; ")
        )
    }
}

/// Heads a stack's lines, which sit indented under it.
struct SidebarStackLine: View {
    let trunk: String
    let count: Int
    var owner: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: StackGraphLayout.symbol)
                .imageScale(.small)
            Text("Stack")
            Text(verbatim: "\(count)")
                .monospacedDigit()
        }
        .font(.caption)
        .emphasis(.subtle)
        .help("A stack of \(count) on \(trunk)")
        .plumeID(
            AccessibilityID.taskStackLine,
            label: owner.map { "Stack · \($0)" } ?? "Stack",
            value: (["\(count) on \(trunk)"] + (owner.map { ["agent: \($0)"] } ?? [])).joined(separator: "; ")
        )
    }

    /// How far a stack's lines sit in from it.
    static let indent: CGFloat = 12
}

/// How many lines of linked work the cap left out.
struct LinkOverflowLine: View {
    let count: Int
    let mark: TaskRowDetails.OverflowMark

    var body: some View {
        HStack(spacing: 4) {
            switch mark {
            case .linear:
                LinearLogo(size: 10).emphasis(.secondary)
            case .requests:
                PinnedPullRequestOverflowLine.symbol
            case .mixed:
                EmptyView()
            }
            Text("+\(count) more")
                .font(.caption)
                .emphasis(.secondary)
        }
        .plumeID(AccessibilityID.taskLinkOverflowLine, value: "\(count)")
    }
}
