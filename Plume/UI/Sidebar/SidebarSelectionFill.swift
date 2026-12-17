import SwiftUI

/// The selected sidebar row's fill: a dim wash rather than the system
/// accent's solid fill, which reads as bright blue over a `themeTint`ed
/// sidebar.
///
/// The wash does not change with the sidebar's focus, only with the
/// window's: an inactive window draws it in the text color.
struct SidebarSelectionFill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appearsActive) private var appearsActive

    let isSelected: Bool
    var tint: Color?
    /// Lines that take the wash in place of the whole row, as a selected
    /// agent of a task row reports them. Empty washes the whole row.
    var lines: [Anchor<CGRect>] = []

    /// How far a partial wash reaches past its lines, above and below.
    static let partialVerticalOutset: CGFloat = 3

    /// The selected wash, shared with the selected tab chip in `TabStripView`.
    /// The accent takes the slash-command list's highlight strength: a hue at
    /// the foreground's wash strength reads as no selection at all.
    static func wash(for colorScheme: ColorScheme, isActive: Bool, tint: Color? = nil) -> Color {
        if isActive {
            (tint ?? ThemeChrome.accent(for: colorScheme))
                .opacity(Emphasis.divider.fillOpacity(for: colorScheme))
        } else {
            Color.chatSurface(.primary, colorScheme: colorScheme)
                .opacity(Emphasis.backgroundTint.fillOpacity(for: colorScheme))
        }
    }

    var body: some View {
        if SidebarSelectionStyle.current == .swiftui {
            animatedBody
        } else if isSelected, !lines.isEmpty {
            GeometryReader { proxy in
                let bounds = partialBounds(in: proxy)
                fill
                    .frame(width: proxy.size.width, height: bounds.height)
                    .offset(y: bounds.minY)
            }
        } else {
            fill
        }
    }

    private func partialBounds(in proxy: GeometryProxy) -> CGRect {
        lines.map { proxy[$0] }.reduce(CGRect.null) { $0.union($1) }
            .insetBy(dx: 0, dy: -Self.partialVerticalOutset)
    }

    private var fill: some View {
        (isSelected ? Self.wash(for: colorScheme, isActive: appearsActive, tint: tint) : .clear)
            .clipShape(.rect(cornerRadius: SidebarMetrics.selectionCornerRadius))
    }

    private var animatedBody: some View {
        GeometryReader { proxy in
            let bounds = lines.isEmpty ? CGRect(origin: .zero, size: proxy.size) : partialBounds(in: proxy)
            Self.wash(for: colorScheme, isActive: appearsActive, tint: tint)
                .clipShape(.rect(cornerRadius: SidebarMetrics.selectionCornerRadius))
                .frame(width: proxy.size.width, height: bounds.height)
                .offset(y: bounds.minY)
                .opacity(isSelected ? 1 : 0)
                .animation(.easeInOut(duration: 0.18 * SwitchTransitionStyle.slowFactor), value: isSelected)
                .animation(.easeInOut(duration: 0.18 * SwitchTransitionStyle.slowFactor), value: bounds)
        }
    }
}

extension View {
    @ViewBuilder
    func sidebarSelectionWashMember(_ isMember: Bool, group: Int?) -> some View {
        if isMember {
            anchorPreference(key: SidebarWashPreference.self, value: .bounds) {
                SidebarWashSource(lines: [$0], group: group)
            }
        } else {
            self
        }
    }
}
