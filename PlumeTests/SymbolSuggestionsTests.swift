import Foundation
import SwiftUI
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
        #expect(list.isTruncated)
        #expect(checked <= SymbolSuggestions.limit + 2)
    }

    @Test func aListThatHoldsEveryMatchIsNotTruncated() {
        let names = (100..<100 + SymbolSuggestions.limit).map { "star.\($0)" }
        let list = SymbolSuggestions(
            index: { SymbolNameIndex(names: names + ["star.undrawable"]) },
            isDrawable: { $0 != "star.undrawable" }
        )
        list.update(text: "star.")
        #expect(list.matches.count == SymbolSuggestions.limit)
        #expect(!list.isTruncated)
    }

    @Test func announcesTheSelectionAndNoMatch() {
        let list = suggestions()
        #expect(list.announcement == nil)
        list.update(text: "sta")
        #expect(list.announcement == "star")
        list.moveSelection(by: 1)
        #expect(list.announcement == "star.fill")
        list.update(text: "nosuch")
        #expect(list.announcement == SymbolSuggestions.noMatchMessage)
        list.dismiss()
        #expect(list.announcement == nil)
    }

    @Test func leavesChordsToTheField() {
        #expect(SymbolSuggestions.takesKey(with: []))
        #expect(SymbolSuggestions.takesKey(with: .numericPad))
        for chord: EventModifiers in [.shift, .option, .command, .control, [.shift, .numericPad]] {
            #expect(!SymbolSuggestions.takesKey(with: chord))
        }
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
        #expect(!list.hasNoMatch)
    }

    /// Return, keypad Enter and Shift-Return all end in this action.
    @Test func submittingPicksOnceThenCloses() {
        let list = suggestions()
        #expect(list.submitAction == .closePopover)
        list.update(text: "sta")
        #expect(list.submitAction == .pick("star"))
        list.dismiss()
        #expect(list.submitAction == .closePopover)
    }

    @Test(arguments: ["star", " star ", "nosuch", "unlisted", ""])
    func submittingWithNothingToPickCloses(_ text: String) {
        let list = suggestions()
        list.update(text: text)
        #expect(list.submitAction == .closePopover)
    }

    /// `star.f` draws but isn't listed, so the match it has is not picked.
    @Test func submittingKeepsAnUnlistedSymbolThatHasMatches() {
        let list = suggestions()
        list.update(text: "star.f")
        #expect(list.matches == ["star.fill"])
        #expect(list.submitAction == .closePopover)
        list.moveSelection(by: 1)
        #expect(list.submitAction == .pick("star.fill"))
    }

    @Test(arguments: [("", false), ("  ", false), ("star", false), (" star ", false), ("sta", true)])
    func closingRestoresTheIconOnlyOverAnInvalidName(text: String, restores: Bool) {
        #expect(SymbolSuggestions.restoresOriginal(onClosingWith: text) { $0 == "star" } == restores)
    }

    @Test func saysSoWhenNothingMatches() {
        let list = suggestions()
        list.update(text: "nosuch")
        #expect(list.hasNoMatch)
        #expect(!list.isShowing)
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
