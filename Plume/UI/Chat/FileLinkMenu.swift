import AppKit
import SwiftUI

/// The right-click menu of a file link in a chat.
@MainActor
enum FileLinkMenu {
    static func entries(for file: ChatLinkOpener.LinkedFile) -> [RowMenu.Entry] {
        var entries: [RowMenu.Entry] = []
        if let document = file.document {
            entries.append(.action("Open in Default App", AccessibilityID.fileLinkOpenItem, isEnabled: true) {
                ChatLinkOpener.openDocument(document)
            })
        }
        entries.append(.action("Reveal in Finder", AccessibilityID.fileLinkRevealItem, isEnabled: true) {
            ChatLinkOpener.reveal(file.url)
        })
        return entries
    }

    /// The menu of a link outside the transcript's selection. No Copy: with
    /// no selection of ours, it would copy whatever has focus.
    static func menu(
        for file: ChatLinkOpener.LinkedFile?, link: URL, pasteboard: NSPasteboard = .general
    ) -> NSMenu {
        RowMenu.make(file.map(entries) ?? [
            .action("Copy Link", AccessibilityID.fileLinkCopyItem, isEnabled: true) {
                pasteboard.clearContents()
                pasteboard.setString(link.absoluteString, forType: .string)
            }
        ])
    }

    /// A stale mount can hold a disk check for minutes.
    private static let lookupLimit: Duration = .milliseconds(250)

    /// Looks up `link`'s file off the main actor, then pops up `menu`, unless
    /// the click has gone stale by then. `menu` gets nil when there is no
    /// file, or the disk didn't answer in time.
    static func popUp(
        link: URL, base: URL?, for event: NSEvent, in view: NSView,
        menu: @escaping @MainActor (ChatLinkOpener.LinkedFile?) -> NSMenu
    ) {
        watchMouseDowns()
        noteMouseDown(event)
        let point = view.convert(event.locationInWindow, from: nil)
        let clicked = event.timestamp
        let window = event.window
        Task { [weak view] in
            let file = await value(within: lookupLimit) { ChatLinkOpener.linkedFile(for: link, relativeTo: base) }
            // A run loop block, since the menu's tracking loop would hold
            // the main actor from inside this task.
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated {
                    guard let view, isStillWanted(
                        clickedAt: clicked,
                        latestMouseDown: latestMouseDown,
                        isInClickedWindow: view.window != nil && view.window === window
                    ) else { return }
                    _ = menu(file ?? nil).popUp(positioning: nil, at: point, in: view)
                }
            }
        }
    }

    nonisolated static func isStillWanted(
        clickedAt: TimeInterval, latestMouseDown: TimeInterval, isInClickedWindow: Bool
    ) -> Bool {
        isInClickedWindow && latestMouseDown <= clickedAt
    }

    /// Nil when `work` takes longer than `limit`.
    nonisolated static func value<Value: Sendable>(
        within limit: Duration, of work: @escaping @Sendable () -> Value
    ) async -> Value? {
        let (stream, continuation) = AsyncStream.makeStream(of: Value?.self)
        // Not a task, which would hold a cooperative thread while it blocks.
        DispatchQueue.global(qos: .userInitiated).async { continuation.yield(work()) }
        let timeout = Task.detached {
            try? await Task.sleep(for: limit)
            continuation.yield(nil)
        }
        defer { timeout.cancel() }
        for await value in stream { return value }
        return nil
    }

    private(set) static var latestMouseDown: TimeInterval = 0
    private static var mouseDownMonitor: Any?

    /// A click that another monitor swallows never reaches this one's.
    static func noteMouseDown(_ event: NSEvent) {
        latestMouseDown = max(latestMouseDown, event.timestamp)
    }

    private static func watchMouseDowns() {
        guard mouseDownMonitor == nil else { return }
        mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            noteMouseDown(event)
            return event
        }
    }
}

extension NSEvent {
    var isContextClick: Bool {
        type == .rightMouseDown || (type == .leftMouseDown && modifierFlags.contains(.control))
    }

    /// False for any other event, whatever modifiers it carries: VoiceOver
    /// holds Control while it presses a link.
    var isControlClick: Bool {
        (type == .leftMouseDown || type == .leftMouseUp) && modifierFlags.contains(.control)
    }
}

/// A file link in one `Text`, by the UTF-16 offsets it covers.
struct FileLinkSpan: Equatable {
    let range: Range<Int>
    let url: URL

    /// None in text from a forge or Linear, which must not name local files.
    nonisolated static func spans(
        in text: AttributedString, relativeTo base: URL?, trust: MarkdownSourceTrust
    ) -> [FileLinkSpan] {
        guard trust == .local else { return [] }
        return text.runs.compactMap { run in
            guard let url = run.link, ChatLinkOpener.resolvedFileURL(for: url, relativeTo: base) != nil else { return nil }
            let start = String(text[..<run.range.lowerBound].characters).utf16.count
            let length = String(text[run.range].characters).utf16.count
            return FileLinkSpan(range: start..<start + length, url: url)
        }
    }

    /// Where `layout`, which draws `text`, puts each span's glyphs, in the
    /// layout's own coordinates.
    static func regions(of spans: [FileLinkSpan], in layout: Text.Layout, text: String) -> [FileLinkRegion] {
        guard let origin = ChatTextGeometry.origin(of: layout) else { return [] }
        let lineStarts = WordReveal.lineStarts(
            of: layout, from: origin, paragraphStarts: WordReveal.paragraphStarts(in: text)
        )
        var regions: [FileLinkRegion] = []
        for (line, lineStart) in zip(layout, lineStarts) {
            for run in line {
                for slice in run {
                    guard let index = slice.characterIndices.first else { continue }
                    let offset = lineStart + origin.distance(to: index)
                    guard let span = spans.first(where: { $0.range.contains(offset) }) else { continue }
                    regions.append(FileLinkRegion(rect: slice.typographicBounds.rect, url: span.url))
                }
            }
        }
        return regions
    }
}

struct FileLinkRegion {
    let rect: CGRect
    let url: URL
}

extension View {
    /// Gives each file link of this `Text`, which draws `text`, the file link
    /// menu when the markdown is local. For markdown outside the transcript's own selection, whose menu
    /// `ChatSelectionTracker` provides.
    func fileLinkContextMenu(_ text: AttributedString) -> some View {
        modifier(FileLinkContextMenu(text: text))
    }
}

private struct FileLinkContextMenu: ViewModifier {
    let text: AttributedString
    @Environment(\.chatLinkDirectory) private var base
    @Environment(\.markdownSourceTrust) private var trust

    func body(content: Content) -> some View {
        let spans = FileLinkSpan.spans(in: text, relativeTo: base, trust: trust)
        if spans.isEmpty {
            content
        } else {
            content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    if let anchored = layouts.first {
                        let origin = proxy[anchored.origin]
                        FileLinkHitArea(
                            regions: FileLinkSpan.regions(of: spans, in: anchored.layout, text: String(text.characters))
                                .map { FileLinkRegion(rect: $0.rect.offsetBy(dx: origin.x, dy: origin.y), url: $0.url) },
                            base: base
                        )
                    }
                }
            }
        }
    }
}

/// Takes only the context clicks over a file link; everything else falls
/// through to the text beneath.
struct FileLinkHitArea: NSViewRepresentable {
    let regions: [FileLinkRegion]
    let base: URL?

    func makeNSView(context: Context) -> HitView { HitView() }

    func updateNSView(_ view: HitView, context: Context) {
        view.regions = regions
        view.base = base
    }

    final class HitView: NSView {
        var regions: [FileLinkRegion] = []
        var base: URL?

        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.isContextClick == true,
                  link(at: convert(point, from: superview)) != nil else { return nil }
            return self
        }

        override func mouseDown(with event: NSEvent) { popUpMenu(for: event) }

        override func rightMouseDown(with event: NSEvent) { popUpMenu(for: event) }

        private func link(at point: NSPoint) -> URL? {
            regions.first { $0.rect.contains(point) }?.url
        }

        private func popUpMenu(for event: NSEvent) {
            guard let link = link(at: convert(event.locationInWindow, from: nil)) else { return }
            FileLinkMenu.popUp(link: link, base: base, for: event, in: self) { FileLinkMenu.menu(for: $0, link: link) }
        }
    }
}
