import Foundation

/// Widths and spacing, resolved against the current font size.
///
/// The column widths scale with the type so the two keep their proportion as
/// the text grows: a reader who enlarges the font gets a wider column, not a
/// narrower one measured in the same points.
struct Dimensions: Equatable {
    /// A readable column of roughly 80 characters, at ~0.5em average glyph
    /// advance for a proportional font.
    let contentWidth: CGFloat

    /// The share of `contentWidth` a pinned info pane may squeeze the chat
    /// down to.
    static let comfortableContentRatio: CGFloat = 2.0 / 3.0

    /// The narrowest prose column that still reads comfortably.
    var comfortableContentWidth: CGFloat { contentWidth * Self.comfortableContentRatio }

    /// Room for what doesn't fit prose measure — code blocks, tables, the
    /// plan panel.
    let bleedWidth: CGFloat

    /// Empty space below the last message, roughly 4-5 lines tall, so the
    /// bottom of the conversation is visually obvious rather than butting
    /// against the composer.
    let listBottomPadding: CGFloat

    /// Breathing room outside a content item's column. It sits outside the
    /// column's clamp, so it costs nothing once the window can seat the full
    /// width and only bites when the window is narrower than that. Prose
    /// inside a bleed row pays this on top of the row's own padding.
    let horizontalEdgePadding: CGFloat = Spacing.s

    /// The same, for a bleed item, so a bleed row reaches closer to the
    /// window edge than the prose inside it. The minimap's rail, at rest, has
    /// to fit within this band, since it overlays the list rather than taking a
    /// column of its own.
    let horizontalBleedPadding: CGFloat = Spacing.s

    /// The widest a chat row lays out. A row given more only centers its
    /// bleed column in the extra, so its layout and height stop changing here.
    var bleedRowWidth: CGFloat { bleedWidth + 2 * horizontalBleedPadding }

    /// Vertical breathing room around a list item.
    let verticalPadding: CGFloat = Spacing.base

    /// The composer panel's widest. Its inset sits outside the content column,
    /// so the text in it lines up with the prose above. A chat too narrow for
    /// that keeps `horizontalBleedPadding` beside the panel instead, which
    /// indents the text slightly.
    var composerPanelWidth: CGFloat { contentWidth + 2 * composerFieldInset }

    /// The gap between the composer panel and the pane's bottom edge.
    let panelInset: CGFloat = Spacing.s

    /// The floating composer panel's corner radius. Every other radius in the
    /// panel derives from this one through `ComposerPanelMetrics`.
    let panelCornerRadius: CGFloat = CornerRadius.panel

    /// The window's own corner, which the sidebar footer's last row curves to
    /// meet.
    let windowCornerRadius: CGFloat = 16

    /// The standard content rhythm within the panel: spacing between rows
    /// (the autocomplete popup, the composer, the statusline), and inset
    /// within a row (the plan dock bar, the controls row's items).
    let panelContentInset: CGFloat = Spacing.xs

    /// The composer's inset from the glass panel's edge, on every side —
    /// shared by its text, its control strip, and the queued-messages strip
    /// that floats above them. Also what `composerFieldCornerRadius` cuts
    /// concentric to. Wider than `suggestionTextInset`, so a suggestion panel
    /// stepping back out by that much still clears the glass.
    let composerFieldInset: CGFloat = Spacing.base

    /// The height the composer's control segments share with the send and
    /// stop circles.
    let composerControlHeight: CGFloat = 22

    /// The radius for a box floating over the composer at its own inset —
    /// the queued-messages strip and the slash-command popup — concentric
    /// with the panel holding them.
    var composerFieldCornerRadius: CGFloat {
        ComposerPanelMetrics.concentricRadius(outer: panelCornerRadius, inset: composerFieldInset)
    }

    /// The steps the chat list's vertical gaps come from. Its base is the
    /// chat's font size, so the gaps grow with the text.
    private let chatScale: SpacingScale

    // The chat list's vertical rhythm, which `ChatBlockSpacing` picks from.

    /// Gap between consecutive one-line rows: tool calls, thinking, group
    /// rows and the turn's toggle row. Tight enough that a run reads as one
    /// list.
    var toolCallSpacing: CGFloat { chatScale.xs }

    /// Gap between two items of a markdown list, and between two pieces of
    /// one split list.
    var listItemSpacing: CGFloat { chatScale.xs }

    /// Gap between two blocks of the agent's text, such as paragraph to
    /// paragraph or prose to code, in one transcript message or two.
    var blockSpacing: CGFloat { chatScale.base }

    /// Gap between the agent's text and a section of one-line rows, on both
    /// sides of the section.
    var toolSectionSpacing: CGFloat { chatScale.xl }

    /// Gap where the speaker changes: between the user's message, a notice
    /// and the agent's turn. The rows carry no vertical inset of their own, so
    /// this is the whole of it.
    var messageSpacing: CGFloat { chatScale.xxl }

    /// Gap above the waiting-on-subagents indicator when it follows the
    /// agent's text. Wider than `toolSectionSpacing` so the indicator reads as
    /// its own footer beneath the reply, never as more of it.
    var workingIndicatorSpacing: CGFloat { chatScale.xxl }

    init(bodySize: CGFloat) {
        contentWidth = bodySize * 40
        bleedWidth = bodySize * 50
        listBottomPadding = bodySize * 4.5
        chatScale = SpacingScale(base: bodySize)
    }

    /// Extra space above a heading, on top of `blockSpacing`. A heading
    /// belongs to the text below it, so the space goes above only, and it
    /// tapers with the level: an h1 opens a section, an h5 barely interrupts.
    func headingTopSpacing(level: Int) -> CGFloat {
        switch level {
        case 1: chatScale.l
        case 2: chatScale.base
        case 3: chatScale.s
        case 4: chatScale.xs
        default: 0
        }
    }

    /// Between one statusline segment and the next. Wider than the panel's
    /// own rhythm because each segment is two stacked lines, and a tighter
    /// gap would read as one column.
    let statuslineSegmentSpacing: CGFloat = Spacing.s

    /// Between a meter's reading and its bar.
    let statuslineMeterSpacing: CGFloat = Spacing.xxs

    /// Above and below the statusline row, which carries two lines per
    /// segment rather than one.
    let statuslineVerticalPadding: CGFloat = Spacing.xs

    /// Between the meters and Remote Control's antenna — wider than
    /// `panelContentInset` so the antenna doesn't read as one more segment of
    /// the group it's actually reporting on.
    let statuslineTrailingGap: CGFloat = Spacing.base

    /// Between one stacked bar and the next. Tight enough that three bars
    /// stand no taller than one meter's reading-over-bar, so the fallback
    /// layout doesn't grow the row.
    let statuslineStackedBarSpacing: CGFloat = Spacing.xxs

    /// Between the clauses of the inline empty-state sentence, which stacks
    /// each dropdown on its own line. Wide enough that where the agent runs
    /// and where it resumes read as separate choices rather than one list.
    let inlineClauseSpacing: CGFloat = Spacing.base

    /// Between a worktree's name and the branch it has out. Wider than the
    /// sentence's line spacing, so the branch reads as a detail hanging off
    /// the name rather than the next line of the sentence.
    let inlineBranchNoteSpacing: CGFloat = Spacing.xs

    /// Added above a dropdown whose glyph sits higher than the text beside
    /// it, so the optical gap matches the one above a plain line.
    let inlineGlyphLeading: CGFloat = Spacing.xxs

    /// How far the branch chip may shrink before the row gives up on the
    /// side-by-side meters — still enough for a few characters and the
    /// truncation ellipsis.
    let statuslineBranchMinWidth: CGFloat = 72

    /// How far the branch chip may grow. Branch names run arbitrarily long,
    /// and past this the name crowds out everything it sits beside.
    let statuslineBranchMaxWidth: CGFloat = 220
}
