import AppKit
import Testing

@testable import Plume

/// Undo in the markdown tab's editor, with keys reaching the real text view
/// through `keyDown`. After each key the harness closes the per-event undo
/// group the way `NSApplication.run` does, so `NSTextView` coalesces typing
/// as it does in the app: each typed word is one undo step, and a caret move
/// starts a new one.
@MainActor
struct MarkdownEditorUndoTests {
    @MainActor private struct Harness {
        let window: NSWindow
        let editor: MarkdownEditorView
        var view: MarkdownEditorTextView { editor.textView }

        func type(_ text: String) throws {
            for character in text {
                try press(String(character), keyCode: character == "\r" ? 36 : 0)
            }
        }

        func left() throws {
            try press(String(UnicodeScalar(NSLeftArrowFunctionKey)!), keyCode: 123, modifiers: [.numericPad, .function])
        }

        private func press(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode
            ))
            view.keyDown(with: event)
            UndoEventGrouping.endEventGroups()
        }

        /// The text after each undo, until there is nothing left to undo.
        func undoSteps() throws -> [String] {
            let manager = try #require(view.undoManager)
            var steps: [String] = []
            while manager.canUndo {
                manager.undo()
                steps.append(view.string)
            }
            return steps
        }

        func close() {
            window.contentView = nil
            window.close()
        }
    }

    private static func makeHarness(text: String) throws -> Harness {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let editor = MarkdownEditorView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = editor
        editor.setText(text)
        window.makeFirstResponder(editor.textView)
        editor.textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        return Harness(window: window, editor: editor)
    }

    @Test func theEditorUndoesWithTheCoordinatorsManager() throws {
        let harness = try Self.makeHarness(text: "")
        defer { harness.close() }
        let manager = try #require(harness.view.undoManager)
        #expect(manager === harness.editor.coordinator.undoManager(for: harness.view))
        #expect(manager !== harness.window.undoManager)
    }

    @Test func typedTextUndoes() throws {
        let harness = try Self.makeHarness(text: "# Title\n")
        defer { harness.close() }
        try harness.type("xyz")
        #expect(harness.view.string == "# Title\nxyz")
        let manager = try #require(harness.view.undoManager)
        while manager.canUndo { manager.undo() }
        #expect(harness.view.string == "# Title\n")
    }

    @Test func aListReturnIsOneUndoStep() throws {
        let harness = try Self.makeHarness(text: "- a")
        defer { harness.close() }
        try harness.type("\r")
        #expect(harness.view.string == "- a\n- ")
        try #require(harness.view.undoManager).undo()
        #expect(harness.view.string == "- a")
    }

    @Test func eachTypedWordIsOneUndoStep() throws {
        let harness = try Self.makeHarness(text: "")
        defer { harness.close() }
        try harness.type("one two\rthree")
        #expect(try harness.undoSteps() == ["one two\n", "one ", ""])
    }

    @Test func aCaretMoveStartsAStep() throws {
        let harness = try Self.makeHarness(text: "")
        defer { harness.close() }
        try harness.type("abc")
        try harness.left()
        try harness.type("x")
        #expect(harness.view.string == "abxc")
        #expect(try harness.undoSteps() == ["abc", ""])
    }

    @Test func redoReplaysOneWordAtATime() throws {
        let harness = try Self.makeHarness(text: "")
        defer { harness.close() }
        try harness.type("one two")
        _ = try harness.undoSteps()
        let manager = try #require(harness.view.undoManager)
        manager.redo()
        #expect(harness.view.string == "one ")
        manager.redo()
        #expect(harness.view.string == "one two")
    }

    @Test func savingKeepsTheUndoSteps() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "undo-\(UUID().uuidString).md")
        try "# Title\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = MarkdownDocument(tabID: UUID(), path: url.path, debounce: .milliseconds(50))
        defer { document.close() }
        document.load()
        await document.loaded()
        let view = document.editor.textView
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertText("one ", replacementRange: NSRange(location: NSNotFound, length: 0))
        UndoEventGrouping.endEventGroups()
        view.insertText("two", replacementRange: NSRange(location: NSNotFound, length: 0))
        UndoEventGrouping.endEventGroups()
        try await document.save()
        let manager = try #require(view.undoManager)
        #expect(manager.canUndo)
        manager.undo()
        #expect(view.string == "# Title\none ")
    }

    @Test(arguments: [
        (typed: "w", previous: " ", starts: true),
        (typed: "w", previous: "\n", starts: true),
        (typed: "w", previous: "\t", starts: true),
        (typed: "w", previous: "a", starts: false),
        (typed: " ", previous: "a", starts: false),
        (typed: " ", previous: " ", starts: false),
        (typed: "\n", previous: "a", starts: false),
        (typed: "-", previous: "\n", starts: true),
        (typed: "", previous: " ", starts: false),
    ])
    func wordStartsAStep(typed: String, previous: Character, starts: Bool) {
        let unit = previous.utf16.first
        #expect(MarkdownUndoSteps.startsStep(typing: typed, after: unit) == starts)
    }

    @Test func theTextsStartIsNotAStep() {
        #expect(!MarkdownUndoSteps.startsStep(typing: "w", after: nil))
    }
}
