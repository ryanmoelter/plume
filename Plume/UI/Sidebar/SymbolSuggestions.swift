import AppKit
import SwiftUI

/// The suggestion list under the icon name field: what it shows, which row is
/// selected, and when it is open.
@Observable
final class SymbolSuggestions {
    static let limit = 20

    private(set) var matches: [String] = []
    /// Nil when the text is already a symbol the list doesn't have, so Return
    /// keeps that name instead of replacing it.
    private(set) var selectedIndex: Int?
    /// More symbols match than the list holds.
    private(set) var isTruncated = false
    private(set) var hasNoMatch = false

    var isShowing: Bool { !matches.isEmpty }

    /// The text the list was last built for.
    @ObservationIgnored private(set) var text = ""
    @ObservationIgnored private let index: () -> SymbolNameIndex
    @ObservationIgnored private let isDrawable: (String) -> Bool

    private var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(
        index: @escaping () -> SymbolNameIndex = { .bundled },
        isDrawable: @escaping (String) -> Bool = { DrawableSymbols.contains($0) }
    ) {
        self.index = index
        self.isDrawable = isDrawable
    }

    func update(text: String) {
        self.text = text
        let name = trimmedText
        guard !name.isEmpty else { return dismiss() }

        let drawable = firstDrawable(index().matches(name), limit: Self.limit + 1)
        matches = Array(drawable.prefix(Self.limit))
        isTruncated = drawable.count > Self.limit
        let isUnlistedSymbol = matches.first != name && isDrawable(name)
        selectedIndex = matches.isEmpty || isUnlistedSymbol ? nil : 0
        hasNoMatch = matches.isEmpty && !isUnlistedSymbol
    }

    /// Stops at the limit, since checking a name can load its symbol.
    private func firstDrawable(_ names: [String], limit: Int) -> [String] {
        var drawable: [String] = []
        for name in names where isDrawable(name) {
            drawable.append(name)
            if drawable.count == limit { break }
        }
        return drawable
    }

    func dismiss() {
        matches = []
        selectedIndex = nil
        isTruncated = false
        hasNoMatch = false
    }

    func moveSelection(by delta: Int) {
        guard !matches.isEmpty else { return }
        guard let current = selectedIndex else {
            selectedIndex = delta > 0 ? 0 : matches.count - 1
            return
        }
        selectedIndex = (current + delta + matches.count) % matches.count
    }

    enum SubmitAction: Equatable {
        case pick(String)
        case closePopover
    }

    /// What one press of Return or Enter does, so it never picks and closes at once.
    var submitAction: SubmitAction { pick.map(SubmitAction.pick) ?? .closePopover }

    /// The selected name, or nil when the field already holds it and there is
    /// nothing to pick.
    var pick: String? {
        guard let selectedIndex, matches[selectedIndex] != trimmedText else { return nil }
        return matches[selectedIndex]
    }

    /// Whether closing the popover on this text restores the icon it opened with.
    static func restoresOriginal(
        onClosingWith text: String,
        isDrawable: (String) -> Bool = { DrawableSymbols.contains($0) }
    ) -> Bool {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && !isDrawable(name)
    }

    static let noMatchMessage = "No matching symbols"

    /// What VoiceOver should say about the list, since focus stays in the field.
    var announcement: String? {
        hasNoMatch ? Self.noMatchMessage : selectedIndex.map { matches[$0] }
    }

    /// Whether the list may take a key: a chord such as Shift-Up edits the field's text instead.
    nonisolated static func takesKey(with modifiers: EventModifiers) -> Bool {
        modifiers.isDisjoint(with: [.shift, .control, .option, .command])
    }
}

/// Which symbol names this macOS can draw, remembered because each first look
/// loads the symbol.
enum DrawableSymbols {
    private static var known: [String: Bool] = [:]

    static func contains(_ name: String) -> Bool {
        if let answer = known[name] { return answer }
        let answer = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        known[name] = answer
        return answer
    }
}
