import SwiftUI

/// Callers name it with `plumeID` and the text as the value, since the text is
/// SwiftUI's own and a driver cannot read it as AppKit text.
struct FailureToast: View, ThemedView {
    @Environment(\.theme) var theme

    let text: String
    /// Glass takes on what is behind it, which over a device's screen can be any color.
    var isOpaque = false
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .imageScale(.small)
                Text(text)
                    .lineLimit(2)
            }
            .font(typography.caption.font)
            .foregroundStyle(colors.danger)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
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

    func body(content: Content) -> some View {
        if isOpaque {
            content
                .background(Color(colors.backgroundRGB), in: .capsule)
                .overlay { Capsule().strokeBorder(colors.divider) }
        } else {
            content.glassEffect(Glass.regular.tint(colors.surfaceTint), in: .capsule)
        }
    }
}
