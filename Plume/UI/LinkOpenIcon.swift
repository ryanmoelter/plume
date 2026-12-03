import SwiftUI

/// The mark on every control that opens a link outside Plume, so each one
/// reads as the same action.
struct LinkOpenIcon: View, ThemedView {
    @Environment(\.theme) var theme

    nonisolated static let symbol = "arrow.up.forward.square"

    var isFilled = false

    var body: some View {
        Image(systemName: isFilled ? "\(Self.symbol).fill" : Self.symbol)
            .foregroundStyle(colors.selection)
    }
}
