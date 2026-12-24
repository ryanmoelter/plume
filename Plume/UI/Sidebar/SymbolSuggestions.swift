import AppKit

/// The suggestion list under the icon name field: what it shows, which row is
/// selected, and when it is open.
@Observable
final class SymbolSuggestions {
    static let limit = 20

    private(set) var matches: [String] = []
    /// Nil when the text is already a symbol the list doesn't have, so Return
    /// keeps that name instead of replacing it.
    private(set) var selectedIndex: Int?
    private(set) var isShowing = false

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

        matches = firstDrawable(index().matches(name))
        let isUnlistedSymbol = matches.first != name && isDrawable(name)
        selectedIndex = matches.isEmpty || isUnlistedSymbol ? nil : 0
        isShowing = !matches.isEmpty || !isUnlistedSymbol
    }

    /// Stops at the limit, since checking a name can load its symbol.
    private func firstDrawable(_ names: [String]) -> [String] {
        var drawable: [String] = []
        for name in names where isDrawable(name) {
            drawable.append(name)
            if drawable.count == Self.limit { break }
        }
        return drawable
    }

    func dismiss() {
        isShowing = false
        matches = []
        selectedIndex = nil
    }

    func moveSelection(by delta: Int) {
        guard !matches.isEmpty else { return }
        guard let current = selectedIndex else {
            selectedIndex = delta > 0 ? 0 : matches.count - 1
            return
        }
        selectedIndex = (current + delta + matches.count) % matches.count
    }

    /// The name Return should put in the field, or nil when the field already
    /// holds it and Return has nothing to pick.
    var pick: String? {
        guard isShowing, let selectedIndex else { return nil }
        let name = matches[selectedIndex]
        return name == trimmedText ? nil : name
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
