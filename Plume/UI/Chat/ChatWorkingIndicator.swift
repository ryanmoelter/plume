import SwiftUI

/// The working ellipsis with a caption beside it, for inline use next to prose
/// rather than in a status list.
struct ChatWorkingIndicator: View {
    /// The main agent's turn is over and only its subagents are working.
    var isWaitingOnSubagents = false

    @Environment(\.workStartedAt) private var workStartedAt

    var body: some View {
        ChatActivityCaption(
            glyph: isWaitingOnSubagents ? .subagents : .ellipsis,
            caption: isWaitingOnSubagents ? .fixed(Self.waitingCaption) : .verb,
            clockStart: workStartedAt,
            verbSeed: workStartedAt
        )
        .listItemPadding(vertical: false)
    }

    static let waitingCaption = "Waiting on subagents…"
}

extension EnvironmentValues {
    /// When the turn in flight started, so the working caption can name a
    /// verb and count up. Nil outside a live chat — a preview, say — where
    /// the caption falls back to plain prose.
    @Entry var workStartedAt: Date?
}
