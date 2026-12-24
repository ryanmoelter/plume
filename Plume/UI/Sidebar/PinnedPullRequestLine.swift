import SwiftUI

/// A pull request pinned to an agent tab, as one line under its name in the sidebar.
struct PinnedPullRequestLine: View {
    let reference: PullRequestReference
    let detail: LinkedPullRequestStore.Detail?
    /// The agent header the line sits under, which tells a driver apart the
    /// same pull request under two agents.
    var owner: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if case .pullRequest(let pull) = detail {
                PullRequestLine(summary: PullRequestSummary(pull), titleKey: reference, forge: reference.forge)
            } else {
                ForgeMarkCell(forge: reference.forge)
                PinnedPullRequestOverflowLine.symbol
                Text(verbatim: reference.numberLabel)
                    .font(.caption)
                    .emphasis(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .help(reference.url)
        .plumeID(
            AccessibilityID.taskPinnedPullRequestLine,
            label: owner.map { "\(reference.numberLabel) · \($0)" } ?? reference.numberLabel,
            value: ([reference.url] + (owner.map { ["agent: \($0)"] } ?? [])).joined(separator: "; ")
        )
    }
}

/// A pull request as one sidebar line: its status, title and number, then
/// the checks and review glyphs the status did not take. The branch's own
/// pull request and pinned ones draw the same way.
struct PullRequestLine: View {
    let summary: PullRequestSummary
    /// What the line belongs to, so a different pull request taking its
    /// place changes the title without a wipe.
    var titleKey: AnyHashable? = nil
    var forge: ForgeKind? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let forge { ForgeMarkCell(forge: forge) }
            glyph(PullRequestRowContent.leading(summary))
            if let title = summary.title {
                TitleFloor {
                    FadeWipeText(title, key: titleKey) {
                        Text($0)
                            .emphasis(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            Text(verbatim: (forge ?? summary.forge).requestNumberLabel(summary.number))
                .emphasis(.secondary)
                .lineLimit(1)
                .fixedSize()
            ForEach(PullRequestRowContent.trailing(summary), id: \.role) {
                glyph($0)
            }
        }
        .font(.caption)
        .imageScale(.small)
    }

    /// Symbols carry little ink at the sidebar's size, so they draw bold.
    private func glyph(_ glyph: PullRequestGlyph) -> some View {
        PullRequestGlyphImage(glyph: glyph, emphasis: .secondary, changeKey: titleKey)
            .fontWeight(.bold)
    }
}

struct PinnedPullRequestOverflowLine: View {
    let count: Int

    static var symbol: some View {
        Image(systemName: "arrow.triangle.pull")
            .font(.caption)
            .imageScale(.small)
            .emphasis(.secondary)
    }

    var body: some View {
        HStack(spacing: 4) {
            Self.symbol
            Text("+\(count) more")
                .font(.caption)
                .emphasis(.secondary)
        }
    }
}
