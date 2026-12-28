import SwiftUI

/// An error's text beside its buttons, or above them when a narrow pane would
/// squeeze the text.
struct ChatErrorBannerLayout<Message: View, Actions: View>: View {
    /// Off for actions with state of their own, which changing the layout
    /// would reset.
    var stacksWhenNarrow = true
    @ViewBuilder let message: Message
    @ViewBuilder let actions: Actions

    private let narrowestTextBeside: CGFloat = 240

    var body: some View {
        if stacksWhenNarrow {
            ViewThatFits(in: .horizontal) {
                row
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    message
                    HStack { actions }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        } else {
            row
        }
    }

    private var row: some View {
        HStack(alignment: .top) {
            message.frame(idealWidth: narrowestTextBeside, alignment: .leading)
            actions
        }
    }
}

/// The buttons under a chat that couldn't start: a row, or equal widths in a
/// column when the row doesn't fit.
struct FailedStartButtonLayout<Buttons: View>: View {
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.s) { buttons }
            VStack(spacing: Spacing.s) { buttons }
                .buttonSizing(.flexible)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}
