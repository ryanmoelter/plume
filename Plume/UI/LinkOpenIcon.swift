import SwiftUI

/// The mark on every control that opens a link, so each one reads as the
/// same action: a square arrow out of Plume, or a chevron for a tab in it.
struct LinkOpenIcon: View, ThemedView {
    @Environment(\.theme) var theme

    nonisolated static let symbol = "arrow.up.forward.square"

    var isFilled = false
    /// Whether the link opens in Plume instead.
    var opensInPlume = false

    var body: some View {
        Image(systemName: opensInPlume ? "chevron.forward" : isFilled ? "\(Self.symbol).fill" : Self.symbol)
            .foregroundStyle(colors.selection)
    }
}
