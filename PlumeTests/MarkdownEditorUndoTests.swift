import AppKit
import Testing

@testable import Plume

/// Undo in the markdown tab's editor, with keys reaching the real text view
/// through `keyDown`. Each key gets its own undo group, as the app's event
/// loop would give it.
@MainActor
struct MarkdownEditorUndoTests {
    @MainActor private struct Harness {
        let window: NSWindow
        let editor: MarkdownEditorView
        var view: MarkdownEditorTextView { editor.textView }

        func type(_ text: String) throws {
            for character in text {
                let keyCode: UInt16 = character == "\r" ? 36 : 0
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: String(character), charactersIgnoringModifiers: String(character),
                    isARepeat: false, keyCode: keyCode
                ))
                let manager = try #require(view.undoManager)
                manager.beginUndoGrouping()
                view.keyDown(with: event)
                manager.endUndoGrouping()
            }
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
        try #require(editor.textView.undoManager).groupsByEvent = false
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
}
