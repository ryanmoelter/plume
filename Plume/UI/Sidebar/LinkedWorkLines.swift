import SwiftUI

extension Palette {
    /// Behind the checked-out item of a stack in the sidebar.
    var currentItemTint: Color { selection.opacity(0.3) }
}

/// A chip in a sidebar line. It only shows: a click on it is a click on
/// the row, so it keeps the row's one target.
private struct SidebarChipStyle: ViewModifier, ThemedView {
    var isCurrent = false
    @Environment(\.theme) var theme
    @Environment(\.rowLineChange) private var change

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Spacing.xxs)
            .animation(RowLineMotion.highlight(isCurrent: isCurrent, change: change)) {
                $0.background(isCurrent ? colors.currentItemTint : colors.surfaceTint, in: .capsule)
            }
    }
}

/// A line's chips, and a count for each number of them that may fold.
///
/// Only a chip's own appearance animates: the row around it lays out at
/// once, so no text ever draws in two places.
private struct FoldingChips<Item: Identifiable, Chip: View>: View {
    let items: [Item]
    @ViewBuilder let chip: (Item) -> Chip

    var body: some View {
        ChipRowLayout {
            ForEach(items) {
                chip($0)
                    .chipRowPart(.chip)
                    .transition(.asymmetric(insertion: .opacity.animation(AgentGroupBar.fade), removal: .identity))
            }
            ForEach(Array(items.indices), id: \.self) { index in
                Text(verbatim: "+\(index + 1)")
                    .sidebarEmphasis(.subtle)
                    .chipRowPart(.overflow(index + 1))
            }
        }
    }
}

/// An issue's pull requests, under its title.
struct SidebarRequestChips: View {
    let requests: [InfoPanePullRequestItem]
    /// The issue they sit on, which tells a driver their repeats apart.
    let issue: String

    var body: some View {
        FoldingChips(items: requests) { item in
            let model = Self.model(item)
            RequestChipContent(model: model, boldsCurrent: false, glyphEmphasis: item.isCurrent ? .primary : .secondary)
                .modifier(SidebarChipStyle(isCurrent: item.isCurrent))
                .help(model.help)
                .plumeID(
                    AccessibilityID.taskRequestChip,
                    label: "\(item.numberLabel) on \(issue)",
                    value: ((item.isCurrent ? ["current"] : [])
                        + [item.summary.map(PullRequestRowContent.accessibilityText) ?? "loading"]).joined(separator: " ")
                )
        }
    }
}

extension SidebarRequestChips {
    static func model(_ item: InfoPanePullRequestItem) -> LinkedRequestChip.Model {
        let model = LinkedRequestChip.Model(item, menuEntries: [], expands: false)
        guard item.isCurrent else { return model }
        return LinkedRequestChip.Model(
            id: model.id, label: model.label, summary: model.summary, help: model.help + "\n" + LinkedLineLook.currentHelp, isCurrent: true
        )
    }
}

/// A flipped pull request's issues, under its title.
struct SidebarIssueChips: View {
    let issues: [InfoPaneFacts.LinearIssueFacts]
    let requestLabel: String

    var body: some View {
        FoldingChips(items: issues) { issue in
            IssueChipContent(issue: issue)
                .modifier(SidebarChipStyle())
                .help(issue.title.map { "\(issue.identifier) \($0)" } ?? issue.identifier)
                .plumeID(
                    AccessibilityID.taskIssueChip,
                    label: LinkedIssueChip.label(issue.identifier, under: requestLabel),
                    value: issue.statusWord ?? issue.stateName ?? ""
                )
        }
    }
}

/// What a linked line shows of where it sits in its row.
struct LinkedLineLook: Equatable {
    var stack: SidebarStackPlace?
    /// What leads a pull request's line in place of its status.
    struct RequestLead: Equatable {
        /// Its mark shows, or a plain request symbol when it has none.
        var forge: ForgeKind?
    }

    /// Tucked behind the status glyph.
    var mark: ForgeKind?
    /// Leaves the mark's room, for a line beside one that has it.
    var reservesMark = false
    var requestLead: RequestLead?

    var hasMarkRoom: Bool { mark != nil || reservesMark }

    /// The checked-out branch of its stack.
    var isCurrent: Bool { stack?.isCurrent == true }

    static let currentHelp = "Checked out here"

    /// A tooltip, saying so when the line is the checked-out branch.
    func help(_ text: String) -> String {
        isCurrent ? [text, Self.currentHelp].filter { !$0.isEmpty }.joined(separator: "\n") : text
    }

    /// The identifier or number: dim after a title, or standing in for it.
    func referenceEmphasis(hasTitle: Bool) -> Emphasis {
        if hasTitle { return .subtle }
        return isCurrent ? .primary : .secondary
    }

    var controlValues: [String] {
        (stack.map { [$0.controlValue] } ?? []) + (mark.map { ["mark: \($0.rawValue)"] } ?? [])
            + (requestLead.map { ["leads: \($0.forge?.rawValue ?? "request")"] } ?? [])
    }
}

/// A linked line's parts behind its status glyph, the forge mark tucked to
/// the glyph's right, over its chips. Every glyph centers in a circle
/// symbol's cell, so a stack's line runs straight through them.
struct LinkedLine<Glyph: View, Content: View, Chips: View>: View, ThemedView {
    let look: LinkedLineLook
    /// A second row, starting at the title. Nil for a line with none.
    var chips: Chips?
    @ViewBuilder let glyph: Glyph
    @ViewBuilder let content: Content
    @Environment(\.theme) var theme
    @Environment(\.rowLineChange) private var change
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var markReach: CGFloat { 7 }
    private static var spacing: CGFloat { Spacing.xxs }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Self.spacing) {
                cell
                    .overlay { glyph.fixedSize() }
                    .anchorPreference(key: SidebarStackNodeAnchor.self, value: .bounds) { $0 }
                    .modifier(ForgeMarkTucked(forge: look.mark, edge: .trailing, reach: Self.markReach, gap: 0.5, animation: markFade))
                    .background { currentHighlight }
                    .trailingRoom(look.hasMarkRoom ? Self.markReach : 0, animation: markMove)
                content
            }
            if let chips {
                HStack(spacing: Self.spacing) {
                    Image(systemName: "circle")
                        .hidden()
                        .trailingRoom(look.hasMarkRoom ? Self.markReach : 0, animation: markMove)
                    chips
                }
                .padding(.top, 1)
                .transition(.rowLine(change))
            }
        }
        .font(.caption)
        .imageScale(.small)
    }

    private var cell: some View { Image(systemName: "circle").hidden() }

    /// Always there, because a removed view would fade out on the timing of
    /// the change before.
    private var currentHighlight: some View {
        // Around the glyph too, which may be wider than its cell.
        ZStack {
            cell
            glyph
        }
        .hidden()
        .fixedSize()
        .background {
            Capsule()
                .fill(colors.currentItemTint)
                .padding(-SidebarStackGraph.currentOutset)
                .trailingRoom(look.mark == nil ? 0 : -Self.markReach, animation: markMove)
        }
        .animation(RowLineMotion.highlight(isCurrent: look.isCurrent, change: change)) { $0.opacity(look.isCurrent ? 1 : 0) }
        .accessibilityHidden(true)
    }

    /// The mark shows only while it has room, clear of the title.
    private var markMove: Animation {
        RowLineMotion.move(delay: look.hasMarkRoom ? 0 : RowLineMotion.phase, reduceMotion: reduceMotion)
    }

    private var markFade: Animation {
        look.mark == nil ? RowLineMotion.fadeOut : RowLineMotion.fadeIn.delay(RowLineMotion.phase)
    }
}

extension LinkedLine where Chips == EmptyView {
    init(look: LinkedLineLook, @ViewBuilder glyph: () -> Glyph, @ViewBuilder content: () -> Content) {
        self.init(look: look, chips: nil, glyph: glyph, content: content)
    }
}

/// A linked line's title, which truncates.
struct LinkedLineTitle: View {
    let title: String
    let key: AnyHashable?
    var isCurrent = false
    @Environment(\.rowLineChange) private var change

    var body: some View {
        FadeWipeText(title, key: key) {
            Text($0)
                .sidebarEmphasis(isCurrent ? .primary : .secondary, animation: RowLineMotion.highlight(isCurrent: isCurrent, change: change))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// A pull request with a line of its own: one that names several issues,
/// with them as chips, or a stack's.
struct LinkedPullRequestLine: View {
    let item: InfoPanePullRequestItem
    let issues: [InfoPaneFacts.LinearIssueFacts]
    var look = LinkedLineLook()
    var owner: String? = nil

    var body: some View {
        PullRequestLine(
            summary: item.summary,
            numberLabel: item.numberLabel,
            titleKey: item.id,
            look: look,
            chips: issues.isEmpty ? nil : SidebarIssueChips(issues: issues, requestLabel: item.numberLabel)
        )
        .help(look.help(PullRequestRowContent.tooltip(item.summary, number: item.number, forge: item.forge, url: item.url?.absoluteString)))
        .plumeID(
            AccessibilityID.taskLinkedPullRequestLine,
            label: owner.map { "\(item.numberLabel) · \($0)" } ?? item.numberLabel,
            value: ((issues.isEmpty ? [] : ["issues: " + issues.map(\.identifier).joined(separator: ", ")])
                + ["status: " + (item.summary.map(PullRequestRowContent.accessibilityText) ?? "loading")]
                + look.controlValues
                + (owner.map { ["agent: \($0)"] } ?? [])).joined(separator: "; ")
        )
    }
}

/// How many lines of linked work the cap left out, under their titles.
struct LinkOverflowLine: View {
    let count: Int
    var look = LinkedLineLook()

    var body: some View {
        LinkedLine(look: look) {
            EmptyView()
        } content: {
            Text("+\(count) more")
                .sidebarEmphasis(.secondary)
                .fixedSize()
        }
        .plumeID(AccessibilityID.taskLinkOverflowLine, value: "\(count)")
    }
}
