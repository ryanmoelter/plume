import GhosttyTheme
import SwiftUI
import Testing
@testable import Plume

/// The yellow find highlight takes the theme's hue nearest Lum's lemon,
/// which on Lum is lemon itself; the accent choice takes the accent.
@MainActor
struct ChatFindHighlightStyleTests {
    private func yellow(in palette: Palette) -> HexRGB {
        ChatFindHighlightStyle.yellow(among: ChatFindHighlightStyle.candidates(
            slot: { palette.rgb(forSlot: $0) },
            extended: { palette.rgb(forExtended: $0, bright: $1) }
        ))
    }

    @Test(arguments: [ColorScheme.dark, .light])
    func lumMarksMatchesInLemon(colorScheme: ColorScheme) throws {
        let lum = try #require(GhosttyRuntime.bundledLumDefinitions)
        #expect(yellow(in: Palette(colorScheme: colorScheme, definitions: lum)) == ExtendedHue.lemon.lumBrightRGB)
    }

    @Test func aThemeWithoutBrightHuesTakesItsYellowOverItsGreen() {
        let definitions = GhosttyThemeResolver.ResolvedDefinitions(
            light: nil,
            dark: GhosttyThemeDefinition(
                name: "Plain",
                background: "000000",
                foreground: "ffffff",
                palette: [1: "cc3333", 2: "33cc33", 3: "aa8800", 4: "3333cc", 5: "cc33cc", 6: "33cccc"]
            )
        )
        let candidates = ChatFindHighlightStyle.candidates(slot: { definitions.dark?.palette[$0].flatMap(HexRGB.init(hex:)) }, extended: { _, _ in nil })
        #expect(ChatFindHighlightStyle.yellow(among: candidates) == HexRGB(hex: "aa8800"))
    }

    @Test func noThemeFallsBackToTheSystemYellow() {
        #expect(yellow(in: Palette(colorScheme: .dark, definitions: nil)) == LinearStateColor.fallbackSlots[3])
    }

    @Test func theAccentChoiceTakesTheAccent() throws {
        let lum = try #require(GhosttyRuntime.bundledLumDefinitions)
        let palette = Palette(colorScheme: .dark, definitions: lum, accent: .palette(slot: 4), isActive: false, findHighlight: .accent)
        let active = Palette(colorScheme: .dark, definitions: lum, accent: .palette(slot: 4))
        #expect(palette.findHighlight.color == active.selection)
    }
}
