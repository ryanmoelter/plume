import SwiftUI

/// A `<details>` section: the summary on a disclosure row, the body as the
/// same markdown stack `MarkdownView` draws.
///
/// The body is outside the transcript's reveal and selection, which
/// `MarkdownBlock.details` gives only the summary. In the transcript the body
/// is therefore not selectable at all; anywhere else it is ordinary
/// selectable text.
struct MarkdownDetailsView: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.markdownIsInTranscript) private var isInTranscript

    let summary: String
    let blocks: [MarkdownBlock]
    var isAgentVoice = false

    @State private var isExpanded: Bool

    init(summary: String, blocks: [MarkdownBlock], isOpen: Bool, isAgentVoice: Bool = false) {
        self.summary = summary
        self.blocks = blocks
        self.isAgentVoice = isAgentVoice
        _isExpanded = State(initialValue: isOpen)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            detailsBody
                .padding(.top, Spacing.xxs)
        } label: {
            InlineMarkdownText(source: summary)
                .font(prose.body.semibold)
                .fixedSize(horizontal: false, vertical: true)
        }
        .plumeID(
            AccessibilityID.markdownDetailsToggle,
            label: summary,
            value: isExpanded ? "expanded" : "collapsed"
        ) {
            withAnimation { isExpanded.toggle() }
        }
    }

    @ViewBuilder
    private var detailsBody: some View {
        let stack = MarkdownView(blocks: blocks, isAgentVoice: isAgentVoice)
            .environment(\.chatItemIsNested, true)
            .environment(\.chatReveal, nil)
        if Self.bodyIsSelectable(inTranscript: isInTranscript) {
            stack
        } else {
            stack
                .environment(\.chatSelectionSpan, nil)
                .environment(\.markdownTextSelectable, false)
                .textSelection(.disabled)
        }
    }

    /// Decided by where the view is, never by whether the summary joined
    /// the selection: an empty one doesn't, and its body must still stay
    /// out of SwiftUI's selection in the transcript.
    static func bodyIsSelectable(inTranscript: Bool) -> Bool {
        !inTranscript
    }

    private var prose: Typography {
        isAgentVoice ? proseTypography : typography
    }
}

#Preview("Details") {
    ScrollView {
        MarkdownView(
            """
            <details>
            <summary><h3>Screenshots</h3></summary>

            Tablet: attach, remove, send, reply.

            | Before | After |
            | --- | --- |
            | one | two |
            </details>

            <details open><summary>Open by default</summary>

            Some **body** text.
            </details>
            """,
            isAgentVoice: true
        )
        .padding()
    }
    .plumeTheme(bodySize: 16)
    .frame(width: 600, height: 400)
}
