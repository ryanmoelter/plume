import AppKit
import Testing
@testable import Plume

/// A titled chip's hidden characters never carry a spelling marker, which
/// would draw as a dot under the chip's title.
@MainActor
struct ComposerChipSpellingTests {
    private let text = "[notes](qzxvk.md) then wrrgh here"
    private let hidden = NSRange(location: 0, length: 17)

    private func view() -> (ComposerNSTextView, NSWindow) {
        let host = ScrollableComposerTextView()
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.composerTextView.string = text
        return (host.composerTextView, window)
    }

    private var chip: ComposerReferenceChip {
        ComposerReferenceChip(range: hidden, glyph: .symbol("doc"), tint: .linkColor, wash: .clear, title: "qzxvk.md")
    }

    private func marked(_ view: NSTextView) -> [NSRange] {
        guard let manager = view.textLayoutManager, let content = manager.textContentManager else { return [] }
        var found: [NSRange] = []
        let start = manager.documentRange.location
        manager.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, range in
            if let state = attributes[.spellingState] as? Int, state != 0 {
                found.append(NSRange(location: content.offset(from: start, to: range.location), length: content.offset(from: range.location, to: range.endLocation)))
            }
            return true
        }
        return found
    }

    private func check(_ view: NSTextView) async {
        view.isContinuousSpellCheckingEnabled = true
        view.checkText(in: NSRange(location: 0, length: (text as NSString).length), types: NSTextCheckingResult.CheckingType.spelling.rawValue, options: [:])
        for _ in 0..<100 where !marked(view).contains(where: { $0.location >= NSMaxRange(hidden) }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func theSpellCheckerMarksNothingUnderATitledChip() async {
        let (view, window) = view()
        view.referenceChips = [chip]
        await check(view)

        #expect(marked(view).contains { $0.location >= NSMaxRange(hidden) })
        #expect(!marked(view).contains { NSIntersectionRange($0, hidden).length > 0 })
        window.close()
    }

    @Test func aMarkerSetBeforeTheChipIsCleared() async {
        let (view, window) = view()
        await check(view)
        #expect(marked(view).contains { NSIntersectionRange($0, hidden).length > 0 })

        view.referenceChips = [chip]

        #expect(!marked(view).contains { NSIntersectionRange($0, hidden).length > 0 })
        window.close()
    }
}
