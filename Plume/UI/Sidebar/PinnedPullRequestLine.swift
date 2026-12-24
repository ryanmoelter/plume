import SwiftUI

/// A pull request pinned to an agent tab, as one line under its name in the sidebar.
struct PinnedPullRequestLine: View {
    let reference: PullRequestReference
    let detail: LinkedPullRequestStore.Detail?
    var look = LinkedLineLook()
    /// The agent header the line sits under, which tells a driver apart the
    /// same pull request under two agents.
    var owner: String? = nil

    var body: some View {
        PullRequestLine(summary: summary, numberLabel: reference.numberLabel, titleKey: reference, look: look)
            .help(reference.url)
            .plumeID(
                AccessibilityID.taskPinnedPullRequestLine,
                label: owner.map { "\(reference.numberLabel) · \($0)" } ?? reference.numberLabel,
                value: ([reference.url] + look.controlValues + (owner.map { ["agent: \($0)"] } ?? [])).joined(separator: "; ")
            )
    }

    private var summary: PullRequestSummary? {
        if case .pullRequest(let pull) = detail { PullRequestSummary(pull) } else { nil }
    }
}

/// A pull request as one sidebar line: its status, title and number, then
/// the checks and review glyphs the status did not take, then its chips. The
/// branch's own pull request and pinned ones draw the same way.
struct PullRequestLine<Chips: View>: View {
    /// Nil until the forge has answered.
    let summary: PullRequestSummary?
    let numberLabel: String
    /// What the line belongs to, so a different pull request taking its
    /// place changes the title without a wipe.
    var titleKey: AnyHashable? = nil
    var look = LinkedLineLook()
    @ViewBuilder var chips: Chips

    var body: some View {
        LinkedLine(look: look) {
            if let summary {
                glyph(PullRequestRowContent.leading(summary))
            } else {
                Image(systemName: "arrow.triangle.pull").emphasis(.secondary)
            }
        } content: {
            if let title = summary?.title {
                LinkedLineTitle(title: title, key: titleKey, emphasis: look.isCurrent ? .primary : .secondary)
            }
            Text(verbatim: numberLabel)
                .emphasis(look.isCurrent && summary?.title == nil ? .primary : .secondary)
                .lineLimit(1)
                .foldablePart(.identifier)
            if let summary {
                ForEach(PullRequestRowContent.trailing(summary), id: \.role) {
                    glyph($0)
                }
            }
            chips
        }
    }

    /// Symbols carry little ink at the sidebar's size, so they draw bold.
    private func glyph(_ glyph: PullRequestGlyph) -> some View {
        PullRequestGlyphImage(glyph: glyph, emphasis: .secondary, changeKey: titleKey)
            .fontWeight(.bold)
    }
}

extension PullRequestLine where Chips == EmptyView {
    init(summary: PullRequestSummary?, numberLabel: String, titleKey: AnyHashable? = nil, look: LinkedLineLook = LinkedLineLook()) {
        self.init(summary: summary, numberLabel: numberLabel, titleKey: titleKey, look: look) { EmptyView() }
    }
}
