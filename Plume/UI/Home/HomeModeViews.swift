import AppKit
import SwiftUI

/// Read mode's stand-in for the composer: one line that opens it.
struct HomeComposePill: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @State private var drafts = DraftStore.shared
    @State private var isHovered = false

    static let placeholder = "Start a new task…"

    /// The draft's first line with text on it, else a count of its images,
    /// or nil for an empty draft.
    nonisolated static func preview(of draft: String, imageCount: Int = 0) -> String? {
        let line = draft.split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        if let line { return line }
        guard imageCount > 0 else { return nil }
        return imageCount == 1 ? "1 image" : "\(imageCount) images"
    }

    var body: some View {
        let preview = Self.preview(
            of: drafts.draft(forTab: HomeComposerTab.tabID),
            imageCount: drafts.attachments(forTab: HomeComposerTab.tabID).count
        )
        Button(action: write) {
            Text(preview ?? Self.placeholder)
                .font(typography.body.font)
                .emphasis(preview == nil ? .subtle : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, dimensions.composerFieldInset)
                .padding(.vertical, 12)
                .background {
                    RoundedRectangle(cornerRadius: dimensions.panelCornerRadius)
                        .fill(isHovered ? Color.chatSurface(.backgroundTint, colorScheme: colorScheme) : .clear)
                }
                .contentShape(.rect(cornerRadius: dimensions.panelCornerRadius))
        }
        .buttonStyle(.plain)
        .glassEffect(glass, in: .rect(cornerRadius: dimensions.panelCornerRadius))
        .help("Write a new task")
        .plumeHover { isHovered = $0 }
        .plumeID(AccessibilityID.homeComposePill, value: preview, invoke: write)
    }

    private func write() {
        HomeComposerTab.shared.compose(from: nil)
    }

    private var glass: Glass {
        ThemeChrome.background(for: colorScheme).map { Glass.regular.tint($0.opacity(0.5)) } ?? .regular
    }
}

extension View {
    /// The window chrome Home adds in both modes: the mode toggle in the
    /// toolbar, and typing anywhere on Home to start writing.
    func homeModeChrome() -> some View {
        toolbar {
            ToolbarItem(placement: .primaryAction) {
                HomeModeToggle()
            }
        }
        .background { HomeTypeToWriteMonitor().allowsHitTesting(false) }
    }
}

private struct HomeModeToggle: View {
    private let home = HomeComposerTab.shared

    var body: some View {
        let mode = home.mode.mode
        Button(action: toggle) {
            Label(
                mode == .read ? "Write a New Task" : "Show Agents",
                systemImage: mode == .read ? "pencil.line" : "eye"
            )
            .labelStyle(.iconOnly)
        }
        .help(mode == .read ? "Write a new task" : "Show agents")
        .plumeID(AccessibilityID.homeModeToggle, value: mode.rawValue, invoke: toggle)
    }

    private func toggle() {
        switch home.mode.mode {
        case .read: home.compose(from: nil)
        case .write: home.mode.show(.read)
        }
    }
}

/// Watches key presses while Home is in a window. Text typed with no text
/// field focused switches Home to write mode and is replayed into the
/// composer once it has focus, so no character is lost.
private struct HomeTypeToWriteMonitor: NSViewRepresentable {
    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ nsView: MonitorView, context: Context) {}

    final class MonitorView: NSView {
        private static let focusAttempts = 30
        private var monitor: Any?
        /// The key that started writing, and any typed before the composer
        /// took focus.
        private var pending: [NSEvent] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                stop()
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.handle(event) ?? event
                }
            }
        }

        private func stop() {
            if !pending.isEmpty { appendToDraft() }
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.attachedSheet == nil,
                  !TerminalShortcutMonitor.isClaimed(characters: event.charactersIgnoringModifiers, flags: event.modifierFlags)
            else { return event }
            if !pending.isEmpty, event.modifierFlags.isDisjoint(with: [.command, .control]) {
                pending.append(event)
                return nil
            }
            guard !(window.firstResponder is NSText),
                  HomeTypeToWrite.startsWriting(
                      characters: event.characters,
                      charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                      modifiers: event.modifierFlags
                  )
            else { return event }
            pending = [event]
            HomeComposerTab.shared.compose(from: nil)
            deliverWhenFocused(in: window, attemptsLeft: Self.focusAttempts)
            return nil
        }

        /// The composer mounts and claims focus a few turns of the run loop
        /// after the switch.
        private func deliverWhenFocused(in window: NSWindow, attemptsLeft: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self, weak window] in
                guard let self, let window else { return }
                if window.firstResponder is ComposerNSTextView {
                    let events = pending
                    pending = []
                    events.forEach(window.sendEvent)
                } else if attemptsLeft > 0 {
                    deliverWhenFocused(in: window, attemptsLeft: attemptsLeft - 1)
                } else {
                    appendToDraft()
                }
            }
        }

        private func appendToDraft() {
            let typed = pending.compactMap {
                HomeTypeToWrite.draftText(characters: $0.characters, modifiers: $0.modifierFlags)
            }.joined()
            pending = []
            let drafts = DraftStore.shared
            drafts.setDraft(drafts.draft(forTab: HomeComposerTab.tabID) + typed, forTab: HomeComposerTab.tabID)
        }
    }
}
