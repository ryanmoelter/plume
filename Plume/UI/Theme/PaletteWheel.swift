import SwiftUI

/// A terminal palette as a color wheel. The regular hues are slices, their
/// bright variants the crust, and the four neutral slots the center.
///
/// The whole wheel is one Tab stop: Left and Right go around a ring, Up and
/// Down move out and in, and Space selects.
struct PaletteWheel: View {
    /// Nil where the theme has no color, which draws an empty, disabled piece.
    let color: (SidebarTint) -> Color?
    /// Draws the selection ring and empty pieces, so it must show against
    /// whatever the wheel sits on.
    let ringColor: Color
    let selection: SidebarTint?
    let extended: Bool
    /// Names colors with Lum's names.
    var lumNames = false
    var scale: CGFloat = 1
    let plumeID: String
    /// Prefixed to each color's name for the control server.
    let plumeLabel: String
    let onSelect: (SidebarTint) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    @State private var cursor: SidebarTint?
    @State private var hovered: SidebarTint?

    private static let space = NamedCoordinateSpace.named("palette-wheel")

    private var layout: PaletteWheelLayout { .layout(extended: extended) }

    private var focused: SidebarTint? { isFocused ? cursor : nil }

    var body: some View {
        let side = PaletteWheelLayout.diameter * scale
        ZStack {
            ZStack {
                ForEach(layout.pieces) { piece in
                    button(piece)
                        .position(x: piece.frame.midX * scale, y: piece.frame.midY * scale)
                        .zIndex(zIndex(piece.tint))
                }
            }
            .id(extended)
            .transition(.opacity)
        }
        .frame(width: side, height: side)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: extended)
        .overlay { markers }
        .plumeHover(coordinateSpace: Self.space, perform: hover)
        .coordinateSpace(Self.space)
        .focusable(interactions: .activate)
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .space], action: handleKey)
        .onChange(of: isFocused) { _, isFocused in
            if isFocused { cursor = startingCursor }
        }
        .onChange(of: selection) { cursor = startingCursor }
        .onChange(of: extended) { cursor = startingCursor }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color wheel")
        .announcesSelection(focused.map(help(for:)))
    }

    private func button(_ piece: PaletteWheelLayout.Piece) -> some View {
        let fill = color(piece.tint)
        return Button { onSelect(piece.tint) } label: {
            PaletteWheelPiece(
                piece: piece,
                scale: scale,
                fill: fill,
                ringColor: ringColor,
                focusColor: theme.colors.selection,
                isSelected: piece.tint == selection,
                isFocused: piece.tint == focused,
                isHovered: piece.tint == hovered
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: selection)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: hovered)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .contentShape(.accessibility, WheelPath(piece.outline, in: piece.frame))
        .help(help(for: piece.tint))
        .accessibilityLabel(help(for: piece.tint))
        .accessibilityAddTraits(piece.tint == selection ? .isSelected : [])
        .accessibilityIdentifier(plumeID)
        .disabled(fill == nil)
    }

    /// The middle of a button's frame can miss its piece, so the control
    /// server gets a frame inside each piece to click instead.
    private var markers: some View {
        ForEach(layout.pieces) { piece in
            Color.clear
                .frame(width: piece.innerSquare * scale, height: piece.innerSquare * scale)
                .plumeID(
                    plumeID,
                    label: "\(plumeLabel) \(Self.plumeName(for: piece.tint))",
                    value: state(of: piece.tint),
                    invoke: { onSelect(piece.tint) }
                )
                .disabled(color(piece.tint) == nil)
                .position(x: piece.middle.x * scale, y: piece.middle.y * scale)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func state(of tint: SidebarTint) -> String? {
        let states = [
            tint == selection ? "selected" : nil,
            tint == focused ? "focused" : nil,
            tint == hovered ? "hovered" : nil,
        ].compactMap { $0 }
        return states.isEmpty ? nil : states.joined(separator: ", ")
    }

    private func zIndex(_ tint: SidebarTint) -> Double {
        if tint == hovered { 3 } else if tint == focused { 2 } else if tint == selection { 1 } else { 0 }
    }

    private var startingCursor: SidebarTint? {
        layout.piece(for: selection)?.tint ?? layout.pieces.first { color($0.tint) != nil }?.tint
    }

    private func hover(_ point: CGPoint?) {
        let tint = point.flatMap {
            layout.piece(at: CGPoint(x: $0.x / scale, y: $0.y / scale), hovered: hovered)?.tint
        }
        let enabled = tint.flatMap { color($0) == nil ? nil : $0 }
        if enabled != hovered { hovered = enabled }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]),
              let cursor
        else { return .ignored }
        let move: PaletteWheelLayout.Move
        switch press.key {
        case .rightArrow: move = .clockwise
        case .leftArrow: move = .counterclockwise
        case .upArrow: move = .outward
        case .downArrow: move = .inward
        default:
            guard color(cursor) != nil else { return .ignored }
            onSelect(cursor)
            return .handled
        }
        self.cursor = layout.tint(move, from: cursor) { color($0) != nil }
        return .handled
    }

    private func help(for tint: SidebarTint) -> String {
        let name = tint.name(lum: lumNames)
        return if case .palette(let slot) = tint { "\(name) (\(slot))" } else { name }
    }

    /// A slot's number, or an extended hue's name prefixed `bright-` for its
    /// bright variant.
    static func plumeName(for tint: SidebarTint) -> String {
        switch tint {
        case .text: "text"
        case .palette(let slot): "\(slot)"
        case .extended(let hue, let bright): bright ? "bright-\(hue.rawValue)" : hue.rawValue
        }
    }
}

/// One piece in a frame of its own size: a tooltip stays up until the pointer
/// leaves the frame, so a frame shared by the pieces would keep a stale name.
struct PaletteWheelPiece: View {
    let piece: PaletteWheelLayout.Piece
    var scale: CGFloat = 1
    let fill: Color?
    let ringColor: Color
    let focusColor: Color
    let isSelected: Bool
    let isFocused: Bool
    let isHovered: Bool

    var body: some View {
        ZStack {
            if let fill {
                path(piece.selectedFill).fill(fill)
                path(piece.outline).fill(fill).opacity(isSelected ? 0 : 1)
            } else {
                path(piece.outline)
                    .stroke(ringColor.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
            path(piece.selectionRing).fill(ringColor).opacity(isSelected ? 1 : 0)
            if isFocused {
                path(isSelected ? piece.selectedFocusRing : piece.focusRing).fill(focusColor)
                path(isSelected ? piece.selectedFocusOutline : piece.focusOutline).fill(ringColor)
            }
        }
        .frame(width: piece.frame.width * scale, height: piece.frame.height * scale)
        .contentShape(path(piece.outline))
        .scaleEffect(
            isHovered ? PaletteWheelLayout.hoverScale : 1,
            anchor: UnitPoint(
                x: (piece.middle.x - piece.frame.minX) / piece.frame.width,
                y: (piece.middle.y - piece.frame.minY) / piece.frame.height
            )
        )
        // One shadow for the piece, not one per layer.
        .compositingGroup()
        .shadow(color: .black.opacity(isHovered ? 0.35 : 0), radius: 2)
    }

    private func path(_ path: Path) -> WheelPath { WheelPath(path, in: piece.frame) }
}

/// A path in the wheel's own points, drawn in a view that covers `bounds` of
/// the wheel.
private nonisolated struct WheelPath: Shape {
    let path: Path
    let bounds: CGRect

    init(_ path: Path, in bounds: CGRect) {
        self.path = path
        self.bounds = bounds
    }

    func path(in rect: CGRect) -> Path {
        let scale = rect.width / bounds.width
        return path.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -bounds.minX, y: -bounds.minY)
        )
    }
}
