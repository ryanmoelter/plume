import SwiftUI
import Testing
@testable import Plume

@MainActor
struct PaletteWheelSnapshotTests {
    private struct States: View {
        @Environment(\.theme) private var theme
        let extended: Bool

        private func wheel(selected: SidebarTint?, focused: SidebarTint?, hovered: SidebarTint?) -> some View {
            ZStack {
                ForEach(PaletteWheelLayout.layout(extended: extended).pieces) { piece in
                    PaletteWheelPiece(
                        piece: piece,
                        fill: theme.colors.color(for: piece.tint),
                        ringColor: theme.colors.foreground,
                        focusColor: theme.colors.selection,
                        isSelected: piece.tint == selected,
                        isFocused: piece.tint == focused,
                        isHovered: piece.tint == hovered
                    )
                    .position(x: piece.frame.midX, y: piece.frame.midY)
                    .zIndex([selected, focused, hovered].contains(piece.tint) ? 1 : 0)
                }
            }
            .frame(width: PaletteWheelLayout.diameter, height: PaletteWheelLayout.diameter)
        }

        var body: some View {
            HStack(spacing: 16) {
                wheel(selected: .palette(slot: 4), focused: .palette(slot: 9), hovered: .palette(slot: 2))
                wheel(selected: .palette(slot: 12), focused: .palette(slot: 12), hovered: .palette(slot: 11))
                wheel(selected: .palette(slot: 7), focused: .palette(slot: 3), hovered: .palette(slot: 8))
            }
            .padding(12)
        }
    }

    @Test func extendedWheel() {
        expectSnapshot(of: States(extended: true), named: "extendedWheel")
    }

    @Test func sixteenSlotWheel() {
        expectSnapshot(of: States(extended: false), named: "sixteenSlotWheel")
    }
}
