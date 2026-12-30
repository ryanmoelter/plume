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
    /// Where the output may be, best first; never empty.
    let outputPaths: [String]

    init?(_ entry: BackgroundTaskTracker.Entry) {
        guard !entry.outputPaths.isEmpty else { return nil }
        id = entry.id
        kind = entry.kind
        title = entry.description ?? entry.kind.label
        outputPaths = entry.outputPaths
    }
}

/// Follows one task's output file, reading its tail off the main actor
/// whenever the CLI writes to it.
@MainActor
@Observable
final class BackgroundTaskOutputStore {
    /// One published reading. Compared by `revision` alone, so the main
    /// actor never walks the text to learn whether it changed.
    struct Output: Equatable {
        let text: String
        let truncated: Bool
        let lineCount: Int
        let revision: Int
        /// From the previous revision's text, or nil to show `text` whole.
        let edit: BackgroundTaskOutput.Edit?

        static func == (lhs: Output, rhs: Output) -> Bool { lhs.revision == rhs.revision }
    }

    enum State: Equatable {
        case loading
        case missing
        case text(Output)
    }

    let candidates: [String]
    /// The first candidate found on disk, kept once found.
    private(set) var path: String?
    private(set) var state: State = .loading

    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var isReading = false
    @ObservationIgnored private var rereadRequested = false
    /// Never reused, so a view that missed a revision can tell.
    @ObservationIgnored private var revision = 0

    init(candidates: [String]) {
        self.candidates = candidates
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        read()
    }

    func stop() {
        isStarted = false
        poll?.cancel()
        poll = nil
        watcher?.stop()
        watcher = nil
    }

    /// Watches the file once one exists; until then, looks again each second.
    private func found(_ resolved: String?) {
        guard isStarted else { return }
        guard let resolved else {
            guard poll == nil else { return }
            poll = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.poll = nil
                self?.read()
            }
            return
        }
        guard path == nil else { return }
        path = resolved
        let watcher = FileWatcher(url: URL(fileURLWithPath: resolved), createsFile: false) { [weak self] in
            self?.read()
        }
        self.watcher = watcher
        watcher.start()
    }

    private nonisolated enum Reading: Sendable {
        case missing
        case unchanged
        case text(String, truncated: Bool, lineCount: Int, edit: BackgroundTaskOutput.Edit?)
    }

    /// One read at a time, and a short pause before the next, so a task
    /// printing as fast as it can costs a few reads a second, not one per write.
    private func read() {
        guard !isReading else {
            rereadRequested = true
            return
        }
        isReading = true
        let known = path
        let candidates = candidates
        let previous: Output? = if case .text(let output) = state { output } else { nil }
        let previousText = previous?.text
        let previousTruncated = previous?.truncated
        Task { [weak self] in
            let (resolved, reading) = await Task.detached(priority: .utility) { () -> (String?, Reading) in
                guard let path = known ?? BackgroundTaskOutput.firstExisting(candidates) else { return (nil, .missing) }
                return (path, Self.reading(path: path, previousText: previousText, previousTruncated: previousTruncated))
            }.value
            guard let self else { return }
            found(resolved)
            switch reading {
            case .missing:
                if state != .missing { state = .missing }
            case .unchanged:
                break
            case .text(let text, let truncated, let lineCount, let edit):
                revision += 1
                state = .text(Output(
                    text: text, truncated: truncated, lineCount: lineCount,
                    revision: revision, edit: edit
                ))
            }
            try? await Task.sleep(for: .milliseconds(150))
            isReading = false
            if rereadRequested {
                rereadRequested = false
                read()
            }
        }
    }

    private nonisolated static func reading(path: String, previousText: String?, previousTruncated: Bool?) -> Reading {
        guard case .text(let text, let truncated) = BackgroundTaskOutput.read(path: path) else { return .missing }
        let lineCount = BackgroundTaskOutput.lineCount(text)
        guard let previousText else { return .text(text, truncated: truncated, lineCount: lineCount, edit: nil) }
        guard let edit = BackgroundTaskOutput.edit(from: previousText, to: text) else {
            return truncated == previousTruncated ? .unchanged
                : .text(text, truncated: truncated, lineCount: lineCount, edit: nil)
        }
        return .text(text, truncated: truncated, lineCount: lineCount, edit: edit)
    }
}

/// A background task's output, live, over the chat, shaped like
/// `SubagentTranscriptOverlay`.
struct BackgroundTaskOutputOverlay: View, ThemedView {
    /// The panel's scale and fade. The output is an AppKit view, which
    /// SwiftUI's scale and opacity never reach, so the transition also tells
    /// it whether the panel is settled and it fades itself.
    struct PanelTransition: Transition {
        func body(content: Content, phase: TransitionPhase) -> some View {
            content
                .scaleEffect(phase.isIdentity ? 1 : 0.96)
                .opacity(phase.isIdentity ? 1 : 0)
                .environment(\.backgroundTaskOutputIsSettled, phase.isIdentity)
        }
    }

    static let revealDelay: TimeInterval = 0.22

    @Environment(\.theme) var theme

    let target: BackgroundTaskOutputTarget
    let isRunning: Bool
    var glass: Glass = .regular
    /// Given the file the overlay found, or its best guess while none exists.
    let onOpenInTerminal: (String) -> Void
    let onClose: () -> Void

    @State private var store: BackgroundTaskOutputStore?
    @State private var appearedAt = Date()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .glassEffect(glass, in: .rect(cornerRadius: CornerRadius.overlay))
        .listItemPadding(bleed: true)
        .padding(.vertical, Spacing.xs)
        .onAppear {
            let store = BackgroundTaskOutputStore(candidates: target.outputPaths)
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
        HStack(spacing: Spacing.s) {
            Image(systemName: target.kind.symbol.name)
                .emphasis(.secondary)
                .frame(width: InfoPaneLayout.iconColumnWidth)
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(target.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(target.id) · \(isRunning ? "Running" : "Ended")")
                    .font(typography.caption.mono)
                    .emphasis(.subtle)
            }
            Spacer()
            Button(action: openInTerminal) {
                Label("Open in Terminal Tab", systemImage: "terminal")
            }
            .controlSize(.small)
            .help("Follow this output with tail -F in a new terminal tab")
            .plumeID(AccessibilityID.backgroundTaskOutputOpenInTerminal, invoke: openInTerminal)
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .emphasis(.secondary)
            }
            .buttonStyle(.plain)
            .paneKeyboardShortcut(.cancelAction)
            .help("Close")
            .plumeID(AccessibilityID.backgroundTaskOutputClose, invoke: onClose)
        }
        .padding(Spacing.s)
    }

    @ViewBuilder
    private var content: some View {
        switch store?.state ?? .loading {
        case .loading:
            Color.clear
        case .missing:
            notice(isRunning ? "Waiting for output…" : "Couldn’t find this task’s output.", detail: outputPath)
        case .text(let output) where output.lineCount == 0:
            notice(isRunning ? "No output yet." : "This task printed nothing.", detail: nil)
        case .text(let output):
            VStack(spacing: 0) {
                if output.truncated {
                    Text("Showing the end of the output")
                        .font(typography.caption.font)
                        .emphasis(.subtle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Spacing.s)
                        .padding(.top, Spacing.xs)
                }
                BackgroundTaskOutputText(
                    output: output,
                    fontSize: typography.caption.size,
                    color: colors.foreground,
                    revealsAt: appearedAt.addingTimeInterval(Self.revealDelay)
                )
                .plumeID(AccessibilityID.backgroundTaskOutputText, label: target.id)
            }
        }
    }

    private func notice(_ message: String, detail: String?) -> some View {
        VStack(spacing: Spacing.xxs) {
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
        .padding(Spacing.l)
    }

    private var outputPath: String {
        store?.path ?? target.outputPaths[0]
    }

    private func openInTerminal() {
        onOpenInTerminal(outputPath)
    }

    private var stateSummary: String {
        switch store?.state ?? .loading {
        case .loading: "loading"
        case .missing: "missing"
        case .text(let output) where output.lineCount == 0: "empty"
        case .text(let output): "\(output.lineCount) lines\(output.truncated ? ", truncated" : "")"
        }
    }

    /// What a driver reads back: the last few lines, enough to see output arrive.
    private static func tail(_ store: BackgroundTaskOutputStore) -> String? {
        guard case .text(let output) = store.state else { return nil }
        return output.text.split(separator: "\n", omittingEmptySubsequences: false).suffix(20).joined(separator: "\n")
    }

    /// Opens a terminal tab beside `source` that follows `path` with
    /// `tail -F`, which waits for a missing file and follows a replaced one.
    static func openInTerminal(path: String, beside source: TaskTab, in task: WorkTask, context: ModelContext) {
        let tab = TaskStore.addTab(to: task, kind: .terminal, pane: source.paneIndex, in: context)
        // Created before the tab mounts, so the tab hosts this command instead of a bare shell.
        _ = SurfaceManager.shared.session(
            for: tab.id,
            options: TerminalSurfaceOptions(
                workingDirectory: TabDirectoryStore.shared.startingDirectory(for: tab, in: task),
                envVars: LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.id),
                command: LoginShellCommand.wrap("tail -F \(shellQuoted(path))")
            )
        )
    }
}

/// Read-only, selectable output in an `NSTextView`, which lays out a quarter
/// megabyte of text without the stall a SwiftUI `Text` that size would cost.
/// Each revision lands as the store's edit where it can, so the reader's
/// selection and place survive output arriving. It stays pinned to the
/// bottom while the reader is there.
private struct BackgroundTaskOutputText: NSViewRepresentable {
    let output: BackgroundTaskOutputStore.Output
    let fontSize: CGFloat
    let color: Color
    let revealsAt: Date

    final class Coordinator {
        var revision = 0
        var fontSize: CGFloat = 0
        var color: Color?
        var reveal: DispatchWorkItem?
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
        textView.textContainerInset = NSSize(width: Spacing.xs, height: Spacing.s)
        scrollView.alphaValue = 0
        apply(to: scrollView, context: context)
        fade(scrollView, context: context)
        DispatchQueue.main.async { Self.scrollToBottom(scrollView) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        apply(to: scrollView, context: context)
        fade(scrollView, context: context)
    }

    /// Hides the text the moment the panel starts to close, and shows it
    /// once the panel has finished growing into place.
    private func fade(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard context.environment.backgroundTaskOutputIsSettled else {
            coordinator.reveal?.cancel()
            coordinator.reveal = nil
            NSAnimationContext.runAnimationGroup { $0.duration = 0; scrollView.alphaValue = 0 }
            return
        }
        guard scrollView.alphaValue < 1, coordinator.reveal == nil else { return }
        let reveal = DispatchWorkItem { [weak scrollView] in
            NSAnimationContext.runAnimationGroup { animation in
                animation.duration = 0.12
                scrollView?.animator().alphaValue = 1
            }
        }
        coordinator.reveal = reveal
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, revealsAt.timeIntervalSinceNow), execute: reveal)
    }

    private func apply(to scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let coordinator = context.coordinator
        let restyled = coordinator.fontSize != fontSize || coordinator.color != color
        guard restyled || coordinator.revision != output.revision else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: NSColor(color),
        ]
        let wasAtBottom = Self.isAtBottom(scrollView)
        let selection = textView.selectedRanges.map(\.rangeValue)
        let origin = scrollView.contentView.bounds.origin
        textView.typingAttributes = attributes

        if !restyled, let edit = output.edit, coordinator.revision == output.revision - 1 {
            let length = storage.length
            let removedHeight = wasAtBottom || edit.dropFront == 0 ? 0 : Self.offset(ofCharacter: edit.dropFront, in: textView)
            storage.beginEditing()
            storage.replaceCharacters(
                in: NSRange(location: edit.dropFront + edit.keep, length: length - edit.dropFront - edit.keep),
                with: NSAttributedString(string: edit.insert, attributes: attributes)
            )
            storage.deleteCharacters(in: NSRange(location: 0, length: edit.dropFront))
            storage.endEditing()
            textView.selectedRanges = Self.shifted(selection, by: edit) as [NSValue]
            if !wasAtBottom { Self.scroll(scrollView, toY: origin.y - removedHeight) }
        } else {
            storage.setAttributedString(NSAttributedString(string: output.text, attributes: attributes))
            let length = storage.length
            let clamped = selection.compactMap { range -> NSValue? in
                guard range.location <= length else { return nil }
                return NSValue(range: NSRange(location: range.location, length: min(range.length, length - range.location)))
            }
            textView.selectedRanges = clamped.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : clamped
            if !wasAtBottom { Self.scroll(scrollView, toY: origin.y) }
        }
        coordinator.revision = output.revision
        coordinator.fontSize = fontSize
        coordinator.color = color
        if wasAtBottom { Self.scrollToBottom(scrollView) }
    }

    /// The selection after `edit`: moved back by what left the front, and
    /// cut off where the replaced end begins.
    private static func shifted(_ ranges: [NSRange], by edit: BackgroundTaskOutput.Edit) -> [NSValue] {
        let shifted = ranges.compactMap { range -> NSValue? in
            let start = max(range.location - edit.dropFront, 0)
            let end = min(range.location + range.length - edit.dropFront, edit.keep)
            guard end >= start else { return nil }
            return NSValue(range: NSRange(location: start, length: end - start))
        }
        return shifted.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : shifted
    }

    /// How far down the view the character at `index` starts, through
    /// TextKit 2; reading `layoutManager` would drop the view to TextKit 1.
    private static func offset(ofCharacter index: Int, in textView: NSTextView) -> CGFloat {
        guard let layout = textView.textLayoutManager,
              let content = layout.textContentManager,
              let location = content.location(content.documentRange.location, offsetBy: index),
              let before = NSTextRange(location: content.documentRange.location, end: location)
        else { return 0 }
        layout.ensureLayout(for: before)
        var y: CGFloat = 0
        layout.enumerateTextSegments(in: NSTextRange(location: location), type: .standard, options: []) { _, frame, _, _ in
            y = frame.minY
            return false
        }
        return y
    }

    private static func scroll(_ scrollView: NSScrollView, toY y: CGFloat) {
        scrollView.documentView?.layoutSubtreeIfNeeded()
        let maxY = max((scrollView.documentView?.frame.height ?? 0) - scrollView.contentView.bounds.height, 0)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, 0), maxY)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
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

extension EnvironmentValues {
    @Entry var backgroundTaskOutputIsSettled = true
}
