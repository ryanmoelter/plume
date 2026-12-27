import AppKit
import Testing

@testable import Plume

#if DEBUG
/// Times one keystroke in the markdown editor hosted in a window, typing
/// mid-text and near the top of a long document, split into the restyle,
/// the layout and the decoration rects a redraw needs, then the redraw
/// after a scroll. Return is timed too, with lines sliding and without.
/// Opt-in, alongside the composer's: pass
/// `TEST_RUNNER_PLUME_COMPOSER_BENCH=<results file>` to `xcodebuild test`;
/// this writes `<results file>.editor`.
@MainActor
struct MarkdownEditorTypingBenchmark {
    private struct Sample {
        var key: Duration
        var restyle: Duration
        var layout: Duration
        var decorations: Duration
        var draw: Duration
        var scroll: Duration
    }

    @Test(.enabled(if: ComposerHostedTypingTests.benchmarkOutput != nil))
    func keystrokeCostOnLongText() async throws {
        var report: [String] = []
        for lineCount in [300, 3000] {
            for nearTop in [false, true] {
                report.append(try await Self.measureKeystrokes(lineCount: lineCount, nearTop: nearTop))
            }
            for animates in [false, true] {
                report.append(try await Self.measureKeystrokes(lineCount: lineCount, nearTop: false, isReturn: true, animates: animates))
            }
        }
        if let output = ComposerHostedTypingTests.benchmarkOutput {
            try report.joined(separator: "\n").write(toFile: output + ".editor", atomically: true, encoding: .utf8)
        }
    }

    private static func measureKeystrokes(
        lineCount: Int, nearTop: Bool, isReturn: Bool = false, animates: Bool = true
    ) async throws -> String {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let editor = MarkdownEditorView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = editor
        editor.lineMotion.reducesMotionOverride = !animates
        defer {
            window.contentView = nil
            window.close()
        }
        let text = ComposerHostedTypingTests.benchmarkText(lineCount: lineCount, withChips: false)
        editor.setText(text)
        let view = editor.textView
        window.makeFirstResponder(view)
        let undoManager = try #require(view.undoManager)
        undoManager.groupsByEvent = false
        try await Task.sleep(for: .milliseconds(100))

        let ns = text as NSString
        let caret = nearTop
            ? NSMaxRange(ns.range(of: "## Section"))
            : NSMaxRange(ns.range(of: "Plain line after code.", range: NSRange(location: ns.length / 2, length: ns.length / 2)))
        view.setSelectedRange(NSRange(location: caret, length: 0))
        view.scrollRangeToVisible(view.selectedRange())

        let clock = ContinuousClock()
        var samples: [Sample] = []
        for round in 0..<13 {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: isReturn ? "\r" : "x", charactersIgnoringModifiers: isReturn ? "\r" : "x",
                isARepeat: false, keyCode: isReturn ? 36 : 7
            ))
            undoManager.beginUndoGrouping()
            var start = clock.now
            view.keyDown(with: event)
            window.layoutIfNeeded()
            let key = clock.now - start
            undoManager.endUndoGrouping()
            start = clock.now
            view.display()
            let draw = clock.now - start
            let clip = editor.scrollView.contentView
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + (round.isMultiple(of: 2) ? 30 : -30)))
            start = clock.now
            view.display()
            let scroll = clock.now - start
            if round >= 3 {
                samples.append(Sample(
                    key: key,
                    restyle: editor.coordinator.lastKeystrokeCost.restyle,
                    layout: editor.coordinator.lastKeystrokeCost.layout,
                    decorations: view.lastDecorationCost,
                    draw: draw,
                    scroll: scroll
                ))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view.string.count == text.count + 13)

        func median(_ value: (Sample) -> Duration) -> String {
            let middle = samples.map(value).sorted()[samples.count / 2]
            return String(format: "%.1f ms", Double(middle.components.seconds) * 1000 + Double(middle.components.attoseconds) / 1e15)
        }
        return "editor lines=\(lineCount)\(nearTop ? " near-top" : "")\(isReturn ? " return \(animates ? "sliding" : "at once")" : "") key=\(median { $0.key }) restyle=\(median { $0.restyle }) "
            + "layout=\(median { $0.layout }) decorations=\(median { $0.decorations }) draw=\(median { $0.draw }) scroll=\(median { $0.scroll })"
    }
}
#endif
