import SwiftUI

/// Every check, failing first; a row with a page opens it.
struct PullRequestChecksList: View, ThemedView {
    @Environment(\.theme) var theme

    let checks: [CheckContext]

    private var entries: [CheckListEntry] {
        CheckListContent.entries(CheckContext.latestRuns(checks), ignored: [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                row(entry)
            }
        }
        .environment(\.infoPaneRowWash, .rounded)
    }

    private func row(_ entry: CheckListEntry) -> some View {
        let glyph = CheckListContent.glyph(for: entry)
        let content = HStack(spacing: Spacing.xs) {
            PullRequestGlyphImage(glyph: glyph)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .emphasis(.primary)
            Spacer(minLength: 0)
            Text(glyph.label)
                .emphasis(.subtle)
            if entry.url != nil { LinkOpenIcon() }
        }
        .font(typography.caption.font)
        return Group {
            if let url = entry.url {
                let open = { ChatLinkOpener.open(.web(url)) }
                Button(action: open) { content }
                    .buttonStyle(InfoPaneRowButtonStyle())
                    .help(url.absoluteString)
                    .plumeID(AccessibilityID.prCheckRow, label: entry.name, value: glyph.label, invoke: open)
            } else {
                content
                    .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                    .plumeID(AccessibilityID.prCheckRow, label: entry.name, value: glyph.label)
            }
        }
    }
}

/// The rollup glyph and `2 of 3 checks passed`.
struct PullRequestChecksSummaryLine: View, ThemedView {
    @Environment(\.theme) var theme

    let summary: ChecksSummary

    var body: some View {
        HStack(spacing: Spacing.xs) {
            if let glyph = PullRequestChipContent.checkGlyph(summary.rollup) {
                PullRequestGlyphImage(glyph: glyph)
            } else {
                Image(systemName: "circle.dashed").emphasis(.subtle)
            }
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(summary.headline)
                    .emphasis(.primary)
                Text(summary.countText)
                    .font(typography.caption.font)
                    .emphasis(.subtle)
            }
        }
    }
}
