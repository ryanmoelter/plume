import SwiftUI

/// Callers name it with `plumeID` and the text as the value, since the text is
/// SwiftUI's own and a driver cannot read it as AppKit text.
struct FailureToast: View, ThemedView {
    @Environment(\.theme) var theme

    let text: String
    /// Glass takes on what is behind it, which over a device's screen can be any color.
    var isOpaque = false
    var lineLimit: Int? = 2
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(spacing: Spacing.xxs) {
                Image(systemName: "exclamationmark.triangle")
                    .imageScale(.small)
                Text(text)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: lineLimit == nil)
            }
            .font(typography.caption.font)
            .foregroundStyle(colors.danger)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xxs)
            .modifier(Backing(isOpaque: isOpaque, colors: colors))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .transition(.opacity)
    }
}

private struct Backing: ViewModifier {
    let isOpaque: Bool
    let colors: Palette
    /// A one-line toast is a capsule at this radius.
    private let shape = RoundedRectangle(cornerRadius: CornerRadius.large)

    func body(content: Content) -> some View {
        if isOpaque {
            content
                .background(Color(colors.backgroundRGB), in: shape)
                .overlay { shape.strokeBorder(colors.divider) }
        } else {
            content.glassEffect(Glass.regular.tint(colors.surfaceTint), in: .capsule)
        }
    }
}
