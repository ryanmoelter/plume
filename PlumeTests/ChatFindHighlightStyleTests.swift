import GhosttyTheme
import SwiftUI
import Testing
@testable import Plume

/// The automatic find highlight takes the theme's regular hue nearest Lum's
/// regular lemon for the appearance, which on Lum is lemon itself; a chosen
/// hue takes that hue's regular variant.
@MainActor
struct ChatFindHighlightStyleTests {
    @Test(arguments: [ColorScheme.dark, .light])
    func lumMarksMatchesInLemon(colorScheme: ColorScheme) throws {
        let lum = try #require(GhosttyRuntime.bundledLumDefinitions)
        let palette = Palette(colorScheme: colorScheme, definitions: lum)
        #expect(palette.findHighlightRGB == ExtendedHue.lemon.lumTextRGB(dark: colorScheme == .dark))
        #expect(palette.findHighlightRGB == palette.rgb(forExtended: .lemon, bright: false))
    }

    @Test func aThemeWithoutExtendedHuesTakesItsYellowOverItsGreen() {
        let definitions = GhosttyThemeResolver.ResolvedDefinitions(
            light: nil,
            dark: GhosttyThemeDefinition(
                name: "Plain",
                background: "000000",
                foreground: "ffffff",
                palette: [1: "cc3333", 2: "33cc33", 3: "aa8800", 4: "3333cc", 5: "cc33cc", 6: "33cccc"]
            )
        )
        let candidates = ChatFindHighlightStyle.candidates(slot: { definitions.dark?.palette[$0].flatMap(HexRGB.init(hex:)) }, extended: { _ in nil })
        #expect(ChatFindHighlightStyle.automatic(among: candidates, dark: true) == HexRGB(hex: "aa8800"))
    }

    /// The bright yellow (11) is Lum's bright lemon exactly, so only a
    /// regular target and regular candidates land on slot 3.
    @Test func aNonLumThemeTakesItsRegularHueNearestRegularLemon() {
        let theme = GhosttyThemeDefinition(
            name: "Plain",
            background: "000000",
            foreground: "ffffff",
            palette: [
                1: "cc3333", 2: "33cc99", 3: "c8a030", 4: "3333cc", 5: "cc33cc", 6: "33cccc",
                9: "ff6666", 10: "66ffcc", 11: "f4cc25", 12: "6666ff", 13: "ff66ff", 14: "66ffff",
            ]
        )
        let palette = Palette(colorScheme: .dark, definitions: .init(light: nil, dark: theme))
        #expect(palette.findHighlightRGB == HexRGB(hex: "c8a030"))
    }

    @Test func noThemeFallsBackToTheSystemYellow() {
        #expect(Palette(colorScheme: .dark, definitions: nil).findHighlightRGB == LinearStateColor.fallbackSlots[3])
    }

    @Test(arguments: [PaletteHue.slot(4), .extended(.blueberry)])
    func aChosenHueTakesItsRegularVariant(hue: PaletteHue) throws {
        let lum = try #require(GhosttyRuntime.bundledLumDefinitions)
        let palette = Palette(colorScheme: .dark, definitions: lum, findHighlight: .hue(hue))
        #expect(palette.findHighlightRGB == palette.color(forSlotOrExtended: hue))
        #expect(palette.findHighlight.color == Color(try #require(palette.rgb(forHue: hue))))
    }
}

private extension Palette {
    func color(forSlotOrExtended hue: PaletteHue) -> HexRGB? {
        switch hue {
        case .slot(let slot): rgb(forSlot: slot)
        case .extended(let hue): rgb(forExtended: hue, bright: false)
        }
    }
}
