import SwiftUI

/// Settings' find highlight choice: automatic, or one of the theme's hues
/// in its regular variant, offered the way the accent color is.
struct ChatFindHighlightPicker: View {
    @State private var settings = AppSettings.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = Palette(
            colorScheme: colorScheme,
            definitions: GhosttyRuntime.shared.resolvedThemeDefinitions,
            extended: GhosttyRuntime.shared.extendedPalette,
            usesExtendedPalette: settings.usesExtendedPalette
        )
        let selection = settings.chatFindHighlight
        LabeledContent {
            Text(selection.name(lum: palette.isLum))
                .foregroundStyle(.secondary)
        } label: {
            Text("Find highlight")
            Text("Marks the matches ⌘F finds in a chat")
                .foregroundStyle(.secondary)
        }
        .plumeID(
            AccessibilityID.settingsChatFindHighlightPicker,
            value: selection.rawValue,
            setValue: { value in
                if let color = ChatFindHighlightColor(rawValue: value) { settings.chatFindHighlight = color }
            }
        )
        let offered = offeredHues(selection: selection)
        // The 12-hue row is too wide to share a line with the caption.
        let layout = offered.count > 6
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        layout {
            CaptionedSwatch("Automatic") {
                swatch(.automatic, color: Color(palette.findHighlightRGB), help: "The theme's color nearest yellow")
            }
            HStack(spacing: 6) {
                ForEach(offered, id: \.self) { hue in
                    let choice = ChatFindHighlightColor.hue(hue)
                    swatch(choice, color: palette.rgb(forHue: hue).map(Color.init), help: choice.name(lum: palette.isLum))
                }
            }
        }
    }

    private func offeredHues(selection: ChatFindHighlightColor) -> [PaletteHue] {
        let selectsExtended = if case .hue(.extended) = selection { true } else { false }
        guard !settings.usesExtendedPalette, !selectsExtended else { return PaletteHue.wheel }
        return PaletteHue.wheel.filter { if case .slot = $0 { true } else { false } }
    }

    private func swatch(_ choice: ChatFindHighlightColor, color: Color?, help: String) -> some View {
        PaletteSwatch(
            color: color,
            ringColor: .primary,
            isSelected: settings.chatFindHighlight == choice,
            help: help,
            plumeID: AccessibilityID.settingsChatFindHighlightSwatch,
            plumeLabel: choice.rawValue,
            select: { settings.chatFindHighlight = choice }
        )
        .disabled(color == nil)
    }
}
