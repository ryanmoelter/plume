import Foundation
import Testing
@testable import Plume

@MainActor
struct SymbolSuggestionsTests {
    private func suggestions(
        _ names: [String] = ["star", "star.fill", "star.new", "star.circle"],
        undrawable: Set<String> = ["star.new", "sta", "s", "nosuch"]
    ) -> SymbolSuggestions {
        SymbolSuggestions(index: { SymbolNameIndex(names: names) }, isDrawable: { !undrawable.contains($0) })
    }

    @Test func hidesNamesThisMacCannotDraw() {
        let list = suggestions()
        list.update(text: "sta")
        #expect(list.matches == ["star", "star.fill", "star.circle"])
        #expect(list.pick == "star")
    }

    @Test func checksOnlyTheRowsItShows() {
        var checked = 0
        let list = SymbolSuggestions(
            index: { SymbolNameIndex(names: (100..<900).map { "star.\($0)" }) },
            isDrawable: { _ in checked += 1; return true }
        )
        list.update(text: "star")
        #expect(list.matches.count == SymbolSuggestions.limit)
        #expect(checked <= SymbolSuggestions.limit + 1)
    }

    @Test func returnHasNothingToPickOnAnExactName() {
        let list = suggestions()
        list.update(text: "star")
        #expect(list.selectedIndex == 0)
        #expect(list.pick == nil)
        list.moveSelection(by: 1)
        #expect(list.pick == "star.fill")
    }

    @Test func aSymbolMissingFromTheListIsKept() {
        let list = suggestions(["star.fill"], undrawable: [])
        list.update(text: "star")
        #expect(list.isShowing)
        #expect(list.pick == nil)
        list.moveSelection(by: 1)
        #expect(list.pick == "star.fill")

        list.update(text: "unlisted")
        #expect(!list.isShowing)
    }

    @Test func saysSoWhenNothingMatches() {
        let list = suggestions()
        list.update(text: "nosuch")
        #expect(list.isShowing)
        #expect(list.matches.isEmpty)
        #expect(list.pick == nil)
    }

    @Test func selectionWraps() {
        let list = suggestions()
        list.update(text: "sta")
        list.moveSelection(by: -1)
        #expect(list.pick == "star.circle")
        list.moveSelection(by: 1)
        #expect(list.pick == "star")
    }

    @Test func dismissStaysClosedUntilTheNextEdit() {
        let list = suggestions()
        list.update(text: "sta")
        list.dismiss()
        #expect(!list.isShowing)
        #expect(list.pick == nil)
        list.update(text: "star")
        #expect(list.isShowing)
        list.update(text: " ")
        #expect(!list.isShowing)
    }
}
