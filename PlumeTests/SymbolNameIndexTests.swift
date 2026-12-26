import Foundation
import Testing
@testable import Plume

struct SymbolNameIndexTests {
    private let index = SymbolNameIndex(names: [
        "starfish.fill", "moon.stars", "star.fill", "bookmark.star", "star", "custard",
        "person.badge.plus", "person.2.badge.plus", "badge.plus.radiowaves.right", "person",
    ])

    @Test func ranksExactThenPrefixThenWordPrefixThenSubstring() {
        #expect(index.matches("star") == [
            "star", "star.fill", "starfish.fill", "moon.stars", "bookmark.star", "custard",
        ])
    }

    @Test func aLaterWordStartOutranksAnEarlierSubstring() {
        let index = SymbolNameIndex(names: ["heart.ear", "xear"])
        #expect(index.matches("ear") == ["heart.ear", "xear"])
    }

    @Test func wordsMatchInAnyOrder() {
        #expect(Set(index.matches("plus person")) == ["person.badge.plus", "person.2.badge.plus"])
        #expect(index.matches("person moon").isEmpty)
    }

    @Test func wordsInNameOrderRankAsAPrefix() {
        #expect(index.matches("person badge") == ["person.badge.plus", "person.2.badge.plus"])
        #expect(index.matches("Person Badge Plus").first == "person.badge.plus")
    }

    @Test func dotsInTheQueryAreLiteral() {
        #expect(index.matches("star.") == ["star.fill"])
        #expect(index.matches("badge.plus").first == "badge.plus.radiowaves.right")
    }

    @Test func languageVariantsRankLast() {
        let index = SymbolNameIndex(names: ["character.ar", "character.bubble", "character", "xcharacter"])
        #expect(index.matches("character") == ["character", "character.bubble", "xcharacter", "character.ar"])
    }

    @Test func aVariantIsStillFoundByName() {
        let index = SymbolNameIndex(names: ["character.ar", "character.arrow", "character"])
        #expect(index.matches("character.ar") == ["character.ar", "character.arrow"])
        #expect(index.matches("character ar").first == "character.ar")
    }

    @Test func aSuffixWithNoListedBaseIsNoVariant() {
        let index = SymbolNameIndex(names: ["sign.or", "sign.or.fill"])
        #expect(index.matches("sign") == ["sign.or", "sign.or.fill"])
    }

    /// The first 20 are what the icon name field shows.
    @Test(arguments: [
        ("textformat", ["textformat.size", "textformat.abc"]),
        ("character", ["character.bubble", "character.book.closed"]),
    ])
    @MainActor func bundledVariantsLeaveRoomForOtherSymbols(query: String, expected: [String]) {
        let shown = SymbolNameIndex.bundled.matches(query).prefix(SymbolSuggestions.limit)
        #expect(shown.first == query)
        #expect(Set(shown).isSuperset(of: expected))
    }

    @Test(arguments: ["", "   ", "nosuchsymbol", "★"])
    func matchesNothing(_ query: String) {
        #expect(index.matches(query).isEmpty)
    }

    @Test @MainActor func bundledListHoldsEveryPopularIcon() {
        let names = Set(SymbolNameIndex.bundled.names)
        #expect(names.count == SymbolNameIndex.bundled.names.count)
        #expect(names.count > 9_000)
        #expect(names.isSuperset(of: SidebarIcons.popular))
    }
}
