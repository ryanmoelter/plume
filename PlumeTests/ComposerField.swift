import AppKit
import SwiftUI
import Testing

@testable import Plume

/// The composer's field in a `ComposerFieldStack` in a window, pinned by its
/// bottom edge as in a chat.
@MainActor
enum ComposerField {
    @MainActor @Observable
    final class Draft {
        var markdown = ""
        var width: CGFloat = 400
        var animation: Animation? = .snappy(duration: 0.2)
        var crossfadeAnimation: Animation? = .easeInOut(duration: 0.2)
        /// Nil slides with `animation`.
        var slideAnimation: Animation?
        var referenceResolver: ComposerReferenceResolver?
        let palette = ReferenceChipPalette(
            colors: Palette(colorScheme: .dark, definitions: nil), colorScheme: .dark, linearStrategy: .themePalette
        )
    }

    /// The row above the field, whose bottom edge is where the field shows from.
    struct FieldTopMarker: NSViewRepresentable {
        final class MarkerView: NSView {
            override var isFlipped: Bool { true }
        }

        func makeNSView(context: Context) -> MarkerView { MarkerView() }
        func updateNSView(_ view: MarkerView, context: Context) {}
    }

    struct Host: View {
        static let height: CGFloat = 500
        static let controlsHeight: CGFloat = 30
        let draft: Draft
        @State private var isFocused = true

        var body: some View {
            var composer = MarkdownComposerTextView(
                text: Binding(get: { draft.markdown }, set: { draft.markdown = $0 }),
                placeholder: "",
                fontSize: 13,
                isFocused: $isFocused,
                sendKey: .commandReturn,
                onSend: {}
            )
            composer.referenceResolver = draft.referenceResolver
            composer.referencePalette = draft.palette
            return VStack(spacing: 0) {
                Spacer(minLength: 0)
                ComposerFieldStack(animation: draft.animation, crossfadeAnimation: draft.crossfadeAnimation, slideAnimation: draft.slideAnimation ?? draft.animation, growsUp: true) {
                    FieldTopMarker().frame(height: 1)
                } field: {
                    composer.padding(.horizontal, -5)
                } controls: {
                    Color.clear.frame(height: Self.controlsHeight)
                }
            }
            .frame(width: draft.width, height: Self.height)
        }
    }

    /// Where everything was after one layout, measured down from the top of
    /// the window's content.
    struct Sample {
        var fieldTop: CGFloat
        var fieldHeight: CGFloat
        var clipOrigin: CGFloat
        var firstLineTop: CGFloat
    }

    final class KeyWindow: NSWindow {
        var isKey = true
        override var isKeyWindow: Bool { isKey }
    }

    final class NonRetinaWindow: NSWindow {
        override var backingScaleFactor: CGFloat { 1 }
    }

    enum WindowKind {
        case standard
        /// Claims to be key, which is when a text view has a caret.
        case key
        case nonRetina

        fileprivate var type: NSWindow.Type {
            switch self {
            case .standard: NSWindow.self
            case .key: KeyWindow.self
            case .nonRetina: NonRetinaWindow.self
            }
        }
    }

    @MainActor final class Harness {
        let window: NSWindow
        let content: NSView
        let host: ScrollableComposerTextView
        private let marker: NSView
        let draft: Draft
        let checks = ManualTimeoutScheduler()

        init(_ text: String, resolver: ComposerReferenceResolver? = nil, store: ReferenceChipStore? = nil, windowKind: WindowKind = .standard) async throws {
            draft = Draft()
            draft.referenceResolver = resolver
            window = windowKind.type.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            content = NSHostingView(rootView: Host(draft: draft))
            window.contentView = content
            content.layoutSubtreeIfNeeded()
            host = try #require(ViewFinder.first(ScrollableComposerTextView.self, in: content))
            marker = try #require(ViewFinder.first(FieldTopMarker.MarkerView.self, in: content))
            host.resizeCheckScheduler = checks
            host.chipTransition.reducesMotionOverride = false
            host.chipTransition.durationOverride = 0
            // The slide of the first text would outlast this.
            host.lineMotion.reducesMotionOverride = true
            view.composerCoordinator?.linkSource.store = store ?? Self.offlineStore()
            window.makeFirstResponder(view)
            view.insertText(text, replacementRange: NSRange(location: 0, length: 0))
            _ = try await settle()
        }

        /// Never looks anything up. The shared store would ask GitHub, and a
        /// bare link whose lookup fails loses its chip.
        private static func offlineStore() -> ReferenceChipStore {
            ReferenceChipStore(dependencies: .init(
                linearIssue: { _ in nil },
                wantLinear: { _, _ in },
                pullRequests: { _ in [:] },
                fileKinds: { _ in [:] },
                sleep: { _ in try? await Task.sleep(for: .seconds(86_400)) },
                now: { Date() }
            ))
        }

        var view: ComposerNSTextView { host.composerTextView }
        var clip: NSClipView { view.enclosingScrollView!.contentView }
        var settledHeight: CGFloat { host.contentHeight(forWidth: host.bounds.width) }

        var isCaretVisible: Bool { ComposerField.isCaretVisible(in: view) }

        private func top(_ view: NSView, _ y: CGFloat) -> CGFloat {
            let y = content.convert(NSPoint(x: 0, y: y), from: view).y
            return content.isFlipped ? y : content.bounds.height - y
        }

        func sample() -> Sample {
            Sample(
                fieldTop: top(marker, marker.bounds.height),
                fieldHeight: host.bounds.height,
                clipOrigin: clip.bounds.minY,
                firstLineTop: top(view, view.textContainerOrigin.y)
            )
        }

        /// Lays out turn by turn until the ease has brought the field to its
        /// text's height, and returns where everything was each turn. The
        /// text view takes its new height before the ease starts, so only the
        /// field's top tells when it is over.
        func settle() async throws -> [Sample] {
            var samples = [sample()]
            var settledTurns = 0
            while settledTurns < 5 {
                content.layoutSubtreeIfNeeded()
                samples.append(sample())
                let settledTop = Host.height - Host.controlsHeight - settledHeight
                settledTurns = abs(samples[samples.count - 1].fieldTop - settledTop) < 0.5 ? settledTurns + 1 : 0
                try await Task.sleep(for: .milliseconds(5))
            }
            return samples
        }

        func layOut(turns: Int = 5) async throws {
            for _ in 0..<turns {
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func type(_ text: String) {
            view.insertText(text, replacementRange: view.selectedRange())
        }

        func close() {
            host.chipTransition.finish()
            window.contentView = nil
            window.close()
        }
    }

    static func isCaretVisible(in view: NSTextView) -> Bool {
        guard let clip = view.enclosingScrollView?.contentView, let layout = view.textLayoutManager,
              let caret = layout.location(layout.documentRange.location, offsetBy: view.selectedRange().location)
        else { return false }
        layout.ensureLayout(for: layout.documentRange)
        var line: CGRect?
        layout.enumerateTextSegments(in: NSTextRange(location: caret), type: .selection) { _, frame, _, _ in
            line = frame.offsetBy(dx: 0, dy: view.textContainerOrigin.y)
            return false
        }
        guard let line else { return false }
        return line.minY >= clip.bounds.minY - 0.5 && line.maxY <= clip.bounds.maxY + 0.5
    }
}
