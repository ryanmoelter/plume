import AppKit
import CryptoKit
import Foundation
import os
import SwiftUI

/// A local note on some lines of a review, sent on in a batch.
nonisolated struct ReviewComment: Identifiable, Equatable, Sendable, Codable {
    typealias Side = DiffSide

    let id: UUID
    var path: String
    let side: Side
    var lines: ClosedRange<Int>
    /// The commented lines' text, as they read when the comment was made.
    let quote: [String]
    var body: String
    /// The commit `lines` count in, for a review of a moving head such as a
    /// pull request's. Nil where the source has no such head.
    var headOid: String?
    /// The commit an old-side draft's `lines` count in: the merge base of
    /// the diff it was written on.
    var baseOid: String?
    /// The code under the draft changed in a newer head, so it has no place
    /// to show and must never be sent with the review.
    var isStale = false
    var staleReason: StaleReason?

    enum StaleReason: String, Codable, Sendable {
        case codeChanged
        case fileRemoved
        /// GitHub takes a comment only on a line inside one of the diff's hunks.
        case outsideDiff
        /// Its commit is gone from the clone, and its text is not in the new diff.
        case notFound

        var explanation: String {
            switch self {
            case .codeChanged: "The code changed in the new commits."
            case .fileRemoved: "The file was removed."
            case .outsideDiff: "The lines are no longer part of the pull request's changes."
            case .notFound: "These lines aren't in the new diff."
            }
        }
    }

    /// The commit `lines` count in.
    var anchorOid: String? { side == .new ? headOid : baseOid }

    init(
        id: UUID = UUID(), path: String, side: Side, lines: ClosedRange<Int>, quote: [String], body: String = "",
        headOid: String? = nil, baseOid: String? = nil, isStale: Bool = false, staleReason: StaleReason? = nil
    ) {
        self.id = id
        self.path = path
        self.side = side
        self.lines = lines
        self.quote = quote
        self.body = body
        self.headOid = headOid
        self.baseOid = baseOid
        self.isStale = isStale
        self.staleReason = staleReason
    }

    private enum CodingKeys: String, CodingKey {
        case id, path, side, lines, quote, body, headOid, baseOid, isStale, staleReason
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        path = try container.decode(String.self, forKey: .path)
        side = try container.decode(Side.self, forKey: .side)
        lines = try container.decode(ClosedRange<Int>.self, forKey: .lines)
        quote = try container.decode([String].self, forKey: .quote)
        body = try container.decode(String.self, forKey: .body)
        headOid = try container.decodeIfPresent(String.self, forKey: .headOid)
        baseOid = try container.decodeIfPresent(String.self, forKey: .baseOid)
        isStale = try container.decodeIfPresent(Bool.self, forKey: .isStale) ?? false
        staleReason = (try? container.decodeIfPresent(String.self, forKey: .staleReason)).flatMap(StaleReason.init(rawValue:))
    }

    /// Anchors on the new side where any line has a new number, since that
    /// is the file the agent can open; a run of removed lines anchors on the
    /// old side.
    init?(path: String, lines: [DiffLine], body: String = "") {
        guard !lines.isEmpty else { return nil }
        let side: Side = lines.contains { $0.newNumber != nil } ? .new : .old
        self.init(path: path, lines: lines, side: side, body: body)
    }

    /// Anchors on `side`, numbered by the lines' numbers there. Nil when no
    /// line has one.
    init?(path: String, lines: [DiffLine], side: Side, body: String = "") {
        let numbers = lines.compactMap { side == .new ? $0.newNumber : $0.oldNumber }
        guard let first = numbers.min(), let last = numbers.max() else { return nil }
        self.init(path: path, side: side, lines: first...last, quote: lines.map(\.text), body: body)
    }

    /// Whether `line` is the last one the comment covers, where it shows.
    func endsAt(_ line: DiffLine) -> Bool {
        ReviewAnchor(self).matches(line, lines.upperBound)
    }

    func startsAt(_ line: DiffLine) -> Bool {
        ReviewAnchor(self).matches(line, lines.lowerBound)
    }
}

/// A review thread from elsewhere, placed after the line it ends at. The
/// host draws it; the document only places and sizes it.
nonisolated struct ReviewInlineThread: Identifiable, Hashable, Sendable {
    let id: String
    let path: String
    let side: DiffSide
    let line: Int
    /// The first line of a thread on a range.
    let startLine: Int?

    init(id: String, path: String, side: DiffSide, line: Int, startLine: Int? = nil) {
        self.id = id
        self.path = path
        self.side = side
        self.line = line
        self.startLine = startLine
    }
}

/// Turns drafted comments into the one message the agent receives.
nonisolated enum ReviewCommentBatch {
    static let maxQuotedLines = 3
    static let maxQuotedLineLength = 120

    static func message(_ comments: [ReviewComment]) -> String {
        let written = comments.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let noun = written.count == 1 ? "comment" : "comments"
        var parts = ["Review \(noun) on the working tree. Address each one:"]
        for comment in written {
            parts.append(section(for: comment))
        }
        return parts.joined(separator: "\n\n")
    }

    private static func section(for comment: ReviewComment) -> String {
        var lines = ["`\(comment.path)` \(location(of: comment))"]
        for text in comment.quote.prefix(maxQuotedLines) {
            lines.append("> " + clipped(text))
        }
        if comment.quote.count > maxQuotedLines {
            lines.append("> …")
        }
        lines.append(comment.body.trimmingCharacters(in: .whitespacesAndNewlines))
        return lines.joined(separator: "\n")
    }

    private static func location(of comment: ReviewComment) -> String {
        let range = comment.lines
        let span = range.count == 1 ? "line \(range.lowerBound)" : "lines \(range.lowerBound)–\(range.upperBound)"
        return comment.side == .old ? "\(span) (removed, numbered at the base)" : span
    }

    private static func clipped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.count > maxQuotedLineLength ? String(trimmed.prefix(maxQuotedLineLength)) + "…" : trimmed
    }
}

/// Drafts on disk, one JSON file per review key, so they outlive a restart.
/// Reads and writes run on a serial queue; a burst of edits writes once.
nonisolated final class ReviewDraftStore: Sendable {
    /// The test host has no bundle ID, so `AppPaths` would point at the
    /// installed app's folder; tests get a scratch one.
    @MainActor static let shared = ReviewDraftStore(directory: NSClassFromString("XCTestCase") == nil
        ? AppPaths.applicationSupport.appending(path: "review-drafts")
        : FileManager.default.temporaryDirectory.appending(path: "review-drafts-\(UUID().uuidString)"))

    let directory: URL
    private let writeDelay: Duration
    private let beforeWrite: @Sendable () async -> Void
    private let queue = DispatchQueue(label: "ReviewDraftStore", qos: .utility)
    private let pending = OSAllocatedUnfairLock<[String: PendingWrite]>(initialState: [:])

    private struct PendingWrite: Sendable {
        let token: UUID
        let task: Task<Void, Never>
        let comments: [ReviewComment]
        let url: URL
    }

    /// `beforeWrite` runs once a save's delay is over, so a test can hold it there.
    init(
        directory: URL,
        writeDelay: Duration = .milliseconds(400),
        beforeWrite: @escaping @Sendable () async -> Void = {}
    ) {
        self.directory = directory
        self.writeDelay = writeDelay
        self.beforeWrite = beforeWrite
    }

    nonisolated func file(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(digest.prefix(32)).json")
    }

    nonisolated func load(key: String) async -> [ReviewComment] {
        let url = file(forKey: key)
        return await withCheckedContinuation { continuation in
            queue.async {
                let comments = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([ReviewComment].self, from: $0) }
                continuation.resume(returning: comments ?? [])
            }
        }
    }

    @discardableResult
    nonisolated func save(_ comments: [ReviewComment], key: String) -> Task<Void, Never> {
        let url = file(forKey: key)
        let directory = directory
        let delay = writeDelay
        let beforeWrite = beforeWrite
        let queue = queue
        let pending = pending
        let token = UUID()
        // Scheduled under the lock, so the write always finds its own entry.
        return pending.withLock { writes in
            let task = Task.detached(priority: .utility) {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await beforeWrite()
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    queue.async {
                        defer { continuation.resume() }
                        // A save past its delay can reach the queue after a later one.
                        guard pending.withLock({ $0[key]?.token == token }) else { return }
                        Self.write(comments, to: url, in: directory)
                        pending.withLock { writes in
                            if writes[key]?.token == token { writes[key] = nil }
                        }
                    }
                }
            }
            writes[key]?.task.cancel()
            writes[key] = PendingWrite(token: token, task: task, comments: comments, url: url)
            return task
        }
    }

    /// Waits for every write scheduled so far.
    nonisolated func flush() async {
        let tasks = pending.withLock { $0.values.map(\.task) }
        for task in tasks { await task.value }
    }

    /// Writes every scheduled save now, blocking, for app termination.
    nonisolated func flushNow() {
        queue.sync {
            let writes = pending.withLock { writes in
                defer { writes = [:] }
                return Array(writes.values)
            }
            for write in writes {
                write.task.cancel()
                Self.write(write.comments, to: write.url, in: directory)
            }
        }
    }

    private nonisolated static func write(_ comments: [ReviewComment], to url: URL, in directory: URL) {
        if comments.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(comments) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// Where a review's comments go: the task's agent tab, through the same
/// `AgentSession.submit` the composer sends with, so a busy agent queues
/// the batch beside the composer's own queued messages.
@MainActor
enum ReviewCommentDelivery {
    enum Target {
        case ready(TaskTab, any AgentSession)
        case unavailable(String)
    }

    /// The selected tab when it is an agent, else the task's first agent tab.
    static func target(in task: WorkTask) -> Target {
        let tabs = task.orderedTabs
        let selected = tabs.first { $0.id == task.selectedTabID && $0.kind == .agent }
        guard let tab = selected ?? tabs.first(where: { $0.kind == .agent }) else {
            return .unavailable("This task has no agent tab")
        }
        guard tab.transport == .headless else {
            return .unavailable("Comments go only to a chat agent tab")
        }
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) else {
            return .unavailable("Start the agent first")
        }
        return .ready(tab, session)
    }

    enum BatchState: Equatable {
        case queued
        case delivered
        /// Taken off the queue, or the queue is gone with its session, so
        /// nothing says it reached the agent.
        case notDelivered
    }

    static func state(of batch: ReviewModel.SentBatch, in task: WorkTask) -> BatchState {
        guard let session = AgentSessionManager.shared.existingSession(for: batch.tabID),
              session.queueWithdrawals.queueID == batch.queueID
        else { return .notDelivered }
        return state(of: batch, queued: session.queuedMessages, withdrawn: session.withdrawnQueuedMessages)
    }

    /// By containment, since the queue can merge the batch into one message
    /// with others.
    static func state(
        of batch: ReviewModel.SentBatch,
        queued: [[UserContentBlock]],
        withdrawn: [[UserContentBlock]]
    ) -> BatchState {
        let text = batch.blocks.normalized.plainText
        let carriesBatch = { (message: [UserContentBlock]) in message.plainText.contains(text) }
        if queued.contains(where: carriesBatch) { return .queued }
        if withdrawn.dropFirst(batch.withdrawnBefore).contains(where: carriesBatch) { return .notDelivered }
        return .delivered
    }

    /// The batch's index in the session's queue, while it waits there.
    static func queuedIndex(of batch: ReviewModel.SentBatch, in task: WorkTask) -> Int? {
        guard let session = AgentSessionManager.shared.existingSession(for: batch.tabID) else { return nil }
        return queuedIndex(of: batch, queued: session.queuedMessages)
    }

    /// Nil when the queue merged the batch into another message, which Cancel
    /// can't take apart.
    static func queuedIndex(of batch: ReviewModel.SentBatch, queued: [[UserContentBlock]]) -> Int? {
        queued.firstIndex(of: batch.blocks.normalized)
    }

    static func send(_ model: ReviewModel, in task: WorkTask, preflight: ClaudePreflight = .live) {
        guard case .ready(let tab, var session) = target(in: task), model.openEditorBlocker == nil else { return }
        model.commitOpenEditors()
        let written = model.writtenComments
        let text = ReviewCommentBatch.message(written)
        let blocks: [UserContentBlock] = [.text(text)]
        if session.hasExited {
            guard let resumed = AgentLauncher.relaunchHeadless(task: task, tab: tab, preflight: preflight) else { return }
            session = resumed
        }
        switch session.submit(blocks: blocks) {
        case .sent:
            model.markDelivered(Set(written.map(\.id)))
        case .queued:
            model.markQueued(.init(
                tabID: tab.id,
                queueID: session.queueWithdrawals.queueID,
                blocks: blocks,
                commentIDs: Set(written.map(\.id)),
                withdrawnBefore: session.withdrawnQueuedMessages.count
            ))
        }
    }

    /// Takes the batch back out of the queue and keeps the drafts.
    static func cancel(_ model: ReviewModel, in task: WorkTask) {
        guard let batch = model.queuedBatch else { return }
        if let index = queuedIndex(of: batch, in: task) {
            AgentSessionManager.shared.existingSession(for: batch.tabID)?.removeQueuedMessage(at: index)
        }
        model.markQueued(nil)
    }
}

/// Where a host sends the written drafts: one button in the comment bar.
/// `deliver` owns clearing what it sent, through `ReviewModel.markDelivered`.
struct ReviewCommentSink {
    let title: String
    var help = "Send every comment"
    /// Why the drafts can't go yet, or nil when they can.
    var unavailableReason: @MainActor ([ReviewComment]) -> String? = { written in
        written.isEmpty ? "Write a comment first" : nil
    }
    let deliver: @MainActor (ReviewModel, [ReviewComment]) -> Void
}

/// The header's comment count, then the host's action on them.
struct ReviewCommentBar<Action: View>: View, ThemedView {
    @Environment(\.theme) var theme
    let model: ReviewModel
    @ViewBuilder let action: () -> Action

    var body: some View {
        let written = model.savedCommentCount
        HStack(spacing: Spacing.xs) {
            if written > 0 {
                Text(written == 1 ? "1 comment" : "\(written) comments")
                    .font(typography.caption.font)
                    .emphasis(.secondary)
                    .plumeID(AccessibilityID.reviewCommentCount, value: "\(written)")
            }
            action()
        }
    }
}

extension ReviewCommentBar where Action == ReviewCommentSinkButton {
    init(model: ReviewModel, sink: ReviewCommentSink) {
        self.init(model: model) { ReviewCommentSinkButton(model: model, sink: sink) }
    }
}

extension ReviewCommentBar where Action == AgentCommentAction {
    /// Sends to the task's agent.
    init(task: WorkTask, model: ReviewModel) {
        self.init(model: model) { AgentCommentAction(task: task, model: model) }
    }
}

struct ReviewCommentSinkButton: View {
    let model: ReviewModel
    let sink: ReviewCommentSink

    var body: some View {
        let reason = model.openEditorBlocker ?? sink.unavailableReason(model.writtenComments)
        if !model.comments.isEmpty {
            Button(sink.title, action: deliver)
                .controlSize(.small)
                .disabled(reason != nil)
                .help(reason ?? sink.help)
                .plumeID(AccessibilityID.reviewCommentSendButton, value: reason, invoke: deliver)
        }
    }

    private func deliver() {
        guard model.openEditorBlocker == nil else { return }
        model.commitOpenEditors()
        sink.deliver(model, model.writtenComments)
    }
}

/// Sending to the task's agent, and the batch while the agent queues it.
struct AgentCommentAction: View, ThemedView {
    @Environment(\.theme) var theme
    let task: WorkTask
    let model: ReviewModel

    var body: some View {
        let written = model.writtenComments.count
        let batchState = model.queuedBatch.map { ReviewCommentDelivery.state(of: $0, in: task) }
        let queued = batchState == .queued
        HStack(spacing: Spacing.xs) {
            if queued {
                Text("Queued")
                    .font(typography.caption.font)
                    .foregroundStyle(colors.attention)
                if let batch = model.queuedBatch, ReviewCommentDelivery.queuedIndex(of: batch, in: task) != nil {
                    Button("Cancel") { ReviewCommentDelivery.cancel(model, in: task) }
                        .controlSize(.small)
                        .plumeID(AccessibilityID.reviewCommentCancelButton, invoke: {
                            ReviewCommentDelivery.cancel(model, in: task)
                        })
                }
            } else if !model.comments.isEmpty {
                sendButton(written: written)
            }
        }
        .onChange(of: batchState, initial: true) { _, state in
            guard let state, state != .queued else { return }
            model.settleQueuedBatch(delivered: state == .delivered)
        }
    }

    private func sendButton(written: Int) -> some View {
        let target = ReviewCommentDelivery.target(in: task)
        let reason: String? = switch target {
        case .ready: model.openEditorBlocker ?? (written == 0 ? "Write a comment first" : nil)
        case .unavailable(let reason): reason
        }
        return Button("Send to agent") { ReviewCommentDelivery.send(model, in: task) }
            .controlSize(.small)
            .disabled(reason != nil)
            .help(reason ?? "Send every comment as one message")
            .plumeID(
                AccessibilityID.reviewCommentSendButton,
                value: reason,
                invoke: { ReviewCommentDelivery.send(model, in: task) }
            )
    }
}

/// A draft below the line it ends at: an editor while it is open, else a
/// card marked Pending.
struct ReviewCommentEditor: View, ThemedView {
    @Environment(\.theme) var theme
    let model: ReviewModel
    let id: UUID

    var body: some View {
        if let comment = model.comments.first(where: { $0.id == id }) {
            card(comment)
        }
    }

    private func card(_ comment: ReviewComment) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Text("Pending")
                    .font(typography.caption.font.weight(.semibold))
                    .foregroundStyle(colors.attention)
                    .padding(.horizontal, Spacing.xs)
                    .padding(.vertical, Spacing.xxxs)
                    .background(colors.attention.opacity(0.15), in: .capsule)
                Text(label(comment))
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                Spacer()
                if !model.isEditing(comment.id) {
                    Button("Edit") { model.beginEditing(comment.id) }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .plumeID(AccessibilityID.reviewCommentEditButton, label: label(comment), invoke: { model.beginEditing(comment.id) })
                }
                Button {
                    model.deleteComment(comment.id)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete comment")
                .plumeID(AccessibilityID.reviewCommentDeleteButton, label: label(comment), invoke: {
                    model.deleteComment(comment.id)
                })
            }
            if let text = model.editingTexts[comment.id] {
                editor(text, comment: comment)
            } else {
                Text(comment.body)
                    .font(typography.body.font)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(Spacing.xs)
        .background(colors.attention.opacity(0.08), in: .rect(cornerRadius: CornerRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium).stroke(colors.attention.opacity(0.3)))
        .padding(.leading, ReviewDocumentMetrics.gutterWidth)
        .padding(.trailing, Spacing.s)
        .padding(.vertical, Spacing.xxs)
    }

    private func editor(_ text: String, comment: ReviewComment) -> some View {
        let label = label(comment)
        return VStack(alignment: .trailing, spacing: Spacing.xs) {
            ReviewDraftTextField(
                text: text,
                font: NSFont.systemFont(ofSize: CGFloat(AppSettings.defaultChatFontSize)),
                onChange: { model.setEditingText($0, for: id) },
                onSubmit: { model.saveEditing(id) },
                onCancel: { model.cancelEditing(id) }
            )
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Leave a comment")
                        .font(typography.body.font)
                        .emphasis(.subtle)
                        .padding(.leading, 5)
                        .padding(.top, Spacing.xxxs)
                        .allowsHitTesting(false)
                }
            }
            .padding(Spacing.xxs)
            .background(colors.background ?? Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: CornerRadius.small))
            .overlay(RoundedRectangle(cornerRadius: CornerRadius.small).stroke(colors.divider))
            .plumeID(AccessibilityID.reviewCommentField, label: label, value: text, setValue: { model.setEditingText($0, for: id) })
            HStack(spacing: Spacing.xs) {
                Text("⌘↩ to save, Esc to cancel")
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                Spacer()
                Button("Cancel") { model.cancelEditing(id) }
                    .controlSize(.small)
                    .plumeID(AccessibilityID.reviewCommentDiscardButton, label: label, invoke: { model.cancelEditing(id) })
                let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(comment.body.isEmpty ? model.addCommentTitle : "Update comment") { model.saveEditing(id) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(isEmpty)
                    .plumeID(AccessibilityID.reviewCommentSaveButton, label: label, invoke: { model.saveEditing(id) })
            }
        }
    }

    private func label(_ comment: ReviewComment) -> String {
        let range = comment.lines
        let span = range.count == 1 ? "Line \(range.lowerBound)" : "Lines \(range.lowerBound)–\(range.upperBound)"
        return comment.side == .old ? "\(span) (base)" : span
    }
}

/// A growing, multi-line field on an AppKit text view. It takes first
/// responder itself when it appears, never through `FocusState`, whose
/// programmatic resign can detach a field editor mid-click.
struct ReviewDraftTextField: NSViewRepresentable {
    let text: String
    let font: NSFont
    let onChange: (String) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> ReviewDraftTextView {
        let view = ReviewDraftTextView()
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.textContainerInset = NSSize(width: 0, height: 2)
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.delegate = context.coordinator
        view.font = font
        view.string = text
        return view
    }

    func updateNSView(_ view: ReviewDraftTextView, context: Context) {
        context.coordinator.field = self
        if view.font != font { view.font = font }
        if view.string != text { view.string = text }
        view.onSubmit = onSubmit
        view.onCancel = onCancel
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReviewDraftTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 400
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var field: ReviewDraftTextField

        init(field: ReviewDraftTextField) {
            self.field = field
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            field.onChange(view.string)
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                field.onCancel()
                return true
            }
            return false
        }
    }
}

final class ReviewDraftTextView: NSTextView {
    var onSubmit: () -> Void = {}
    var onCancel: () -> Void = {}
    private var hasFocused = false

    /// Lines the field shows before it scrolls.
    static let minimumLines = 3

    func height(forWidth width: CGFloat) -> CGFloat {
        let font = font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let padding = (textContainer?.lineFragmentPadding ?? 5) * 2
        let measured = string.isEmpty || string.hasSuffix("\n") ? string + " " : string
        let rect = NSAttributedString(string: measured, attributes: [.font: font]).boundingRect(
            with: CGSize(width: max(width - padding, 1), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let line = ceil(font.ascender - font.descender + font.leading)
        return max(ceil(rect.height), line * CGFloat(Self.minimumLines)) + textContainerInset.height * 2
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !hasFocused else { return }
        hasFocused = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window === window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        let returnKeys: Set<UInt16> = [36, 76]
        if returnKeys.contains(event.keyCode), event.modifierFlags.contains(.command) {
            onSubmit()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let returnKeys: Set<UInt16> = [36, 76]
        if window?.firstResponder === self, returnKeys.contains(event.keyCode), event.modifierFlags.contains(.command) {
            onSubmit()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

}
