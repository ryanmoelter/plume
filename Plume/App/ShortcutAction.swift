import Foundation
import SwiftUI

/// A menu command whose chord the user can reassign.
///
/// The four new-item commands, the four cycling commands, Send Now, Home,
/// Search All Conversations, the web tab's navigation commands and the
/// composer's formatting keys are rebindable. Every other chord
/// `PlumeCommands` binds stays fixed, because it either matches a macOS-wide
/// convention (⌘W) or is positional (⌘1…⌘9).
nonisolated enum ShortcutAction: String, CaseIterable, Identifiable, Codable {
    case newTask
    case newTerminalTask
    case newAgentTab
    case newTerminalTab
    case nextTab
    case previousTab
    case nextTask
    case previousTask
    case sendNow
    case nextModel
    case nextProvider
    case showHome
    case searchConversations
    case formatBold
    case formatItalic
    case formatCode
    case formatLink
    case openLocation
    case reloadPage
    case stopLoading
    case goBack
    case goForward

    var id: String { rawValue }

    var label: String {
        switch self {
        case .newTask: "New Agent Task"
        case .newTerminalTask: "New Terminal Task"
        case .newAgentTab: "New Chat Tab"
        case .newTerminalTab: "New Terminal Tab"
        case .nextTab: "Next Tab"
        case .previousTab: "Previous Tab"
        case .nextTask: "Next Task"
        case .previousTask: "Previous Task"
        case .sendNow: "Send Now"
        case .nextModel: "Next Model"
        case .nextProvider: "Next Provider"
        case .showHome: "Home"
        case .searchConversations: "Search All Conversations…"
        case .formatBold: "Bold"
        case .formatItalic: "Italic"
        case .formatCode: "Code"
        case .formatLink: "Link"
        case .openLocation: "Open Location…"
        case .reloadPage: "Reload Page"
        case .stopLoading: "Stop Loading"
        case .goBack: "Back"
        case .goForward: "Forward"
        }
    }

    /// The composer's text view handles these chords itself. They have no
    /// menu item, and a terminal must never be made to give them up.
    var isComposerFormatting: Bool { composerStyle != nil }

    var composerStyle: ComposerInlineFormatting.Style? {
        switch self {
        case .formatBold: .bold
        case .formatItalic: .italic
        case .formatCode: .code
        case .formatLink: .link
        default: nil
        }
    }

    /// Menu commands that act only on a focused web tab. A terminal never
    /// gives their chords up, so ⌘L and ⌘R still reach its program.
    var isWebTab: Bool {
        switch self {
        case .openLocation, .reloadPage, .stopLoading, .goBack, .goForward: true
        default: false
        }
    }

    /// The menu commands a focused terminal gives its chords up to.
    static var menuActions: [ShortcutAction] { allCases.filter { !$0.isComposerFormatting && !$0.isWebTab } }
    static var webTabActions: [ShortcutAction] { allCases.filter(\.isWebTab) }
    static var composerFormattingActions: [ShortcutAction] { allCases.filter(\.isComposerFormatting) }

    /// Nil for an action that ships unbound and gets a chord only when the
    /// user records one.
    var defaultShortcut: MenuShortcut? {
        switch self {
        case .newTask: MenuShortcut("n")
        case .newTerminalTask: MenuShortcut("n", modifiers: [.command, .option])
        case .newAgentTab: MenuShortcut("t")
        case .newTerminalTab: MenuShortcut("t", modifiers: [.command, .option])
        case .nextTab: MenuShortcut("]", modifiers: [.command, .shift])
        case .previousTab: MenuShortcut("[", modifiers: [.command, .shift])
        case .nextTask: MenuShortcut("]")
        case .previousTask: MenuShortcut("[")
        case .sendNow: nil
        case .nextModel: MenuShortcut("\t", modifiers: .option)
        case .nextProvider: MenuShortcut("\t", modifiers: [.option, .shift])
        case .showHome: MenuShortcut("h", modifiers: [.command, .shift])
        case .searchConversations: MenuShortcut("f", modifiers: [.command, .shift])
        case .formatBold: MenuShortcut("b")
        case .formatItalic: MenuShortcut("i")
        case .formatCode: MenuShortcut("e")
        case .formatLink: MenuShortcut("k")
        case .openLocation: MenuShortcut("l")
        case .reloadPage: MenuShortcut("r")
        case .stopLoading: MenuShortcut(".")
        // ⌘[ and ⌘] are Previous and Next Task.
        case .goBack, .goForward: nil
        }
    }
}

/// The user's chord for every rebindable action, with unbound actions falling
/// back to their default.
///
/// `PlumeShortcuts` reads from here and `TerminalShortcutMonitor` claims from
/// the same values, so rebinding a chord moves both at once. Persisted whole,
/// as one JSON blob, rather than a key per action: the set is small and always
/// read together, and one blob keeps a partial write from leaving half the
/// bindings stale.
nonisolated struct ShortcutBindings: Equatable, Codable {
    /// An action present here with a nil value is deliberately unbound: its
    /// chord went to another action, and falling back to its default would
    /// hand it a chord that action now owns.
    private var overrides: [ShortcutAction: MenuShortcut?]

    init(overrides: [ShortcutAction: MenuShortcut?] = [:]) {
        self.overrides = overrides
    }

    /// The chord bound to `action`, or nil when it has none.
    subscript(action: ShortcutAction) -> MenuShortcut? {
        overrides[action] ?? action.defaultShortcut
    }

    /// The menu actions' chords, which is what a terminal may be asked to give
    /// up. Composer formatting chords stay out.
    var all: [MenuShortcut] { ShortcutAction.menuActions.compactMap { self[$0] } }

    func isCustomized(_ action: ShortcutAction) -> Bool { overrides[action] != nil }

    /// Assigns `shortcut` to `action`, unbinding any other action that already
    /// held it. Two menu items sharing a chord leaves AppKit to pick one, so
    /// the loser would silently stop working. Returns false, changing
    /// nothing, for a chord in `PlumeShortcuts.reserved`.
    @discardableResult
    mutating func assign(_ shortcut: MenuShortcut, to action: ShortcutAction) -> Bool {
        guard !PlumeShortcuts.reserved.contains(shortcut) else { return false }
        for other in ShortcutAction.allCases where other != action && self[other] == shortcut {
            overrides[other] = .some(nil)
        }
        overrides[action] = shortcut
        return true
    }

    mutating func reset(_ action: ShortcutAction) {
        overrides[action] = nil
    }

    mutating func resetAll() {
        overrides = [:]
    }

    /// The conflicting action, if `shortcut` is already bound elsewhere.
    func conflict(for shortcut: MenuShortcut, excluding action: ShortcutAction) -> ShortcutAction? {
        ShortcutAction.allCases.first { $0 != action && self[$0] == shortcut }
    }
}

/// Encoded as an object keyed by action, whose value is the chord or `null`
/// for a deliberately unbound action. Written by hand because a dictionary of
/// optionals keyed by a non-`String` type encodes as a flat array otherwise.
nonisolated extension ShortcutBindings {
    private struct ActionKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
        init(_ action: ShortcutAction) { stringValue = action.rawValue }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ActionKey.self)
        var overrides: [ShortcutAction: MenuShortcut?] = [:]
        for action in ShortcutAction.allCases {
            let key = ActionKey(action)
            guard container.contains(key) else { continue }
            let shortcut = try container.decodeIfPresent(MenuShortcut.self, forKey: key)
            // Recorded before the chord was reserved; the action falls back
            // to its default.
            if let shortcut, PlumeShortcuts.reserved.contains(shortcut) { continue }
            overrides[action] = shortcut
        }
        let held = overrides.values.compactMap { $0 }
        for action in ShortcutAction.allCases where overrides[action] == nil {
            if let shortcut = action.defaultShortcut, held.contains(shortcut) {
                overrides[action] = .some(nil)
            }
        }
        self.init(overrides: overrides)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ActionKey.self)
        for action in ShortcutAction.allCases where isCustomized(action) {
            let key = ActionKey(action)
            if let shortcut = self[action] {
                try container.encode(shortcut, forKey: key)
            } else {
                try container.encodeNil(forKey: key)
            }
        }
    }
}
