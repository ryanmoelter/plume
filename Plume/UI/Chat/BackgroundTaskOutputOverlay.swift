import AppKit
import GhosttyTerminal
import SwiftData
import SwiftUI

/// The background task whose output is open over the chat. Held as a value,
/// so the overlay keeps showing what a task printed after it ends.
struct BackgroundTaskOutputTarget: Equatable {
    let id: String
    let kind: BackgroundTaskTracker.Kind
    let title: String
    let outputPath: String

    init?(_ entry: BackgroundTaskTracker.Entry) {
        guard let outputPath = entry.outputPath else { return nil }
        id = entry.id
        kind = entry.kind
        title = entry.description ?? entry.kind.label
        self.outputPath = outputPath
    }
}

/// Follows one task's output file, reading its tail off the main actor
/// whenever the CLI writes to it.
@MainActor
@Observable
final class BackgroundTaskOutputStore {
    enum State: Equatable {
        case loading
        case missing
        case text(String, truncated: Bool)
    }

    let path: String
    private(set) var state: State = .loading

    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var isReading = false
    @ObservationIgnored private var rereadRequested = false

    init(path: String) {
        self.path = path
    }

    func start() {
        guard watcher == nil else { return }
        let watcher = FileWatcher(url: URL(fileURLWithPath: path), createsFile: false) { [weak self] in
            self?.read()
        }
        self.watcher = watcher
        watcher.start()
        read()
    }

    func stop() {
        watcher?.stop()
        watcher = nil
    }

    /// One read at a time, and a short pause before the next, so a task
    /// printing as fast as it can costs a few reads a second, not one per write.
    private func read() {
        guard !isReading else {
            rereadRequested = true
            return
        }
        isReading = true
        let path = path
        Task { [weak self] in
            let reading = await Task.detached(priority: .utility) { BackgroundTaskOutput.read(path: path) }.value
            guard let self else { return }
            let state: State = switch reading {
            case .missing: .missing
            case .text(let text, let truncated): .text(text, truncated: truncated)
            }
            if self.state != state { self.state = state }
            try? await Task.sleep(for: .milliseconds(150))
            isReading = false
            if rereadRequested {
                rereadRequested = false
                read()
            }
        }
    }
}

/// A background task's output, live, over the chat, shaped like
/// `SubagentTranscriptOverlay`.
struct BackgroundTaskOutputOverlay: View, ThemedView {
    @Environment(\.theme) var theme

    let target: BackgroundTaskOutputTarget
    let isRunning: Bool
    var glass: Glass = .regular
    let onOpenInTerminal: () -> Void
    let onClose: () -> Void

    @State private var store: BackgroundTaskOutputStore?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .glassEffect(glass, in: .rect(cornerRadius: 12))
        .listItemPadding(bleed: true)
        .padding(.vertical, 8)
        .onAppear {
            let store = BackgroundTaskOutputStore(path: target.outputPath)
            self.store = store
            store.start()
        }
        .onDisappear { store?.stop() }
        .plumeID(
            AccessibilityID.backgroundTaskOutput,
            label: target.id,
            value: stateSummary,
            lazyValue: { [store] in store.flatMap(Self.tail) }
        )
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: target.kind.symbol.name)
                .emphasis(.secondary)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(target.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(target.id) · \(isRunning ? "Running" : "Ended")")
                    .font(typography.caption.mono)
                    .emphasis(.subtle)
            }
            Spacer()
            Button(action: onOpenInTerminal) {
                Label("Open in Terminal Tab", systemImage: "terminal")
            }
            .controlSize(.small)
            .help("Follow this output with tail -f in a new terminal tab")
            .plumeID(AccessibilityID.backgroundTaskOutputOpenInTerminal, invoke: onOpenInTerminal)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .emphasis(.secondary)
            }
            .buttonStyle(.plain)
            .paneKeyboardShortcut(.cancelAction)
            .help("Close")
            .plumeID(AccessibilityID.backgroundTaskOutputClose, invoke: onClose)
        }
        .padding(12)
    }

    @ViewBuilder
    private var content: some View {
        switch store?.state ?? .loading {
        case .loading:
            Color.clear
        case .missing:
            notice("This task’s output file isn’t there.", detail: target.outputPath)
        case .text(let text, _) where text.isEmpty:
            notice(isRunning ? "No output yet." : "This task printed nothing.", detail: nil)
        case .text(let text, let truncated):
            VStack(spacing: 0) {
                if truncated {
                    Text("Showing the end of the output")
                        .font(typography.caption.font)
                        .emphasis(.subtle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                }
                BackgroundTaskOutputText(
                    text: text,
                    font: .monospacedSystemFont(ofSize: typography.caption.size, weight: .regular),
                    color: NSColor(colors.foreground)
                )
                .plumeID(AccessibilityID.backgroundTaskOutputText, label: target.id)
            }
        }
    }

    private func notice(_ message: String, detail: String?) -> some View {
        VStack(spacing: 4) {
            Text(message)
                .font(typography.body.font)
                .emphasis(.subtle)
            if let detail {
                Text(detail)
                    .font(typography.caption.mono)
                    .emphasis(.subtle)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }

    private var stateSummary: String {
        switch store?.state ?? .loading {
        case .loading: "loading"
        case .missing: "missing"
        case .text(let text, _) where text.isEmpty: "empty"
        case .text(let text, let truncated):
            "\(text.split(separator: "\n", omittingEmptySubsequences: false).count) lines\(truncated ? ", truncated" : "")"
        }
    }

    /// What a driver reads back: the last few lines, enough to see output arrive.
    private static func tail(_ store: BackgroundTaskOutputStore) -> String? {
        guard case .text(let text, _) = store.state else { return nil }
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(20).joined(separator: "\n")
    }

    /// Opens a terminal tab beside `source` that follows `path` with `tail -f`.
    static func openInTerminal(path: String, beside source: TaskTab, in task: WorkTask, context: ModelContext) {
        let tab = TaskStore.addTab(to: task, kind: .terminal, pane: source.paneIndex, in: context)
        // Created before the tab mounts, so the tab hosts this command instead of a bare shell.
        _ = SurfaceManager.shared.session(
            for: tab.id,
            options: TerminalSurfaceOptions(
                workingDirectory: TabDirectoryStore.shared.startingDirectory(for: tab, in: task),
                envVars: LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.id),
                command: LoginShellCommand.wrap("tail -f \(shellQuoted(path))")
            )
        )
    }
}

/// Read-only, selectable output in an `NSTextView`, which lays out a quarter
/// megabyte of text without the stall a SwiftUI `Text` that size would cost.
/// It stays pinned to the bottom while the reader is there, and holds still
/// once they scroll up.
private struct BackgroundTaskOutputText: NSViewRepresentable {
    let text: String
    let font: NSFont
    let color: NSColor

    final class Coordinator {
        var shown = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 10)
        apply(to: scrollView, context: context)
        DispatchQueue.main.async { Self.scrollToBottom(scrollView) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        apply(to: scrollView, context: context)
    }

    private func apply(to scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let restyled = textView.typingAttributes[.font] as? NSFont != font
            || textView.typingAttributes[.foregroundColor] as? NSColor != color
        let shown = context.coordinator.shown
        guard restyled || shown != text else { return }
        let wasAtBottom = Self.isAtBottom(scrollView)
        textView.typingAttributes = attributes
        // Appending keeps the reader's selection, which replacing would drop.
        if !restyled, text.hasPrefix(shown) {
            storage.append(NSAttributedString(string: String(text.dropFirst(shown.count)), attributes: attributes))
        } else {
            storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        context.coordinator.shown = text
        if wasAtBottom { Self.scrollToBottom(scrollView) }
    }

    private static func isAtBottom(_ scrollView: NSScrollView) -> Bool {
        guard let document = scrollView.documentView else { return true }
        return scrollView.contentView.bounds.maxY >= document.frame.height - 24
    }

    private static func scrollToBottom(_ scrollView: NSScrollView) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.scrollRangeToVisible(NSRange(location: (textView.string as NSString).length, length: 0))
    }
}
