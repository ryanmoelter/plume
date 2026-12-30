import GhosttyTheme
import SwiftUI

/// One terminal theme's palette on its own background, then the text color
/// and the system accent. Every swatch but the text color picks the accent
/// color; nil is the system accent.
struct ThemePaletteView: View {
    let definition: GhosttyThemeDefinition
    /// Disambiguates swatches for the control server when a pair shows two
    /// palettes.
    let label: String
    let selection: SidebarTint?
    let extended: Bool
    let extendedColors: ExtendedPalette.Colors?
    let onSelect: (SidebarTint?) -> Void

    private var foreground: Color { Color(hex: definition.foreground) ?? .primary }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(definition.name)
                .font(.subheadline)
                .foregroundStyle(foreground.opacity(0.7))
            HStack(spacing: Spacing.base) {
                PaletteWheel(
                    color: color(for:),
                    ringColor: foreground,
                    selection: selection,
                    extended: extended,
                    lumNames: extendedColors?.isLum == true,
                    scale: SwatchMetrics.regular / SwatchMetrics.compact,
                    plumeID: AccessibilityID.settingsAccentSwatch,
                    plumeLabel: label,
                    onSelect: { onSelect($0) }
                )
                VStack(alignment: .leading, spacing: Spacing.base) {
                    captions
                }
            }
        }
        .padding(Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(hex: definition.background) ?? .clear,
            in: .rect(cornerRadius: CornerRadius.medium)
        )
    }

    private func color(for tint: SidebarTint) -> Color? {
        ThemeChrome.tintRGB(tint, in: definition, extended: extendedColors).map(Color.init)
    }

    @ViewBuilder
    private var captions: some View {
        CaptionedSwatch("Text", captionColor: foreground.opacity(0.7)) {
            Circle()
                .fill(foreground)
                .frame(width: SwatchMetrics.regular, height: SwatchMetrics.regular)
        }
        CaptionedSwatch("System", captionColor: foreground.opacity(0.7)) {
            PaletteSwatch(
                color: Color(nsColor: .controlAccentColor),
                ringColor: foreground,
                isSelected: selection == nil,
                help: "The system accent color",
                plumeID: AccessibilityID.settingsAccentSwatch,
                plumeLabel: "\(label) system",
                select: { onSelect(nil) }
            )
        }
    }
}
