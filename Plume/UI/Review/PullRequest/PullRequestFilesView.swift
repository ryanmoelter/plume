import AppKit
import SwiftUI

/// Every file a pull request changes, as one diff document read from a
/// local clone, with the pull request's threads inline and a pending review
/// built from drafts.
struct PullRequestFilesView: View {
    let reviewing: any PullRequestReviewing
    let session: PullRequestFilesSession
    /// Folders that may hold a clone, the tab's own first.
    let candidates: [String]
    let tabID: UUID
    let isFocused: Bool

    var body: some View {
        Group {
            switch session.phase {
            case .loaded:
                if let model = session.model {
                    PullRequestFilesLoaded(
                        reviewing: reviewing, session: session, model: model,
                        candidates: candidates, tabID: tabID, isFocused: isFocused
                    )
                    .id(ObjectIdentifier(model))
                }
            case .idle, .loading:
                ProgressView("Fetching \(reviewing.reference.shorthand)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .noClone:
                noClone
            case .failed(let message):
                failed(message)
            }
        }
        .overlay(alignment: .topLeading) {
            Color.clear.frame(width: 1, height: 1)
                .plumeID(AccessibilityID.prFilesState, label: failureMessage, value: session.phase.plumeValue)
        }
        .plumeID(AccessibilityID.prFiles, value: session.phase.plumeValue)
        .onAppear(perform: load)
        .onChange(of: reviewing.detail?.headRefOid) { load() }
    }

    private var failureMessage: String? {
        if case .failed(let message) = session.phase { return message }
        return nil
    }

    private func load() {
        guard let detail = reviewing.detail else { return }
        session.load(detail, candidates: candidates)
    }

    private func retry() {
        guard let detail = reviewing.detail else { return }
        session.reload(detail, candidates: candidates)
    }

    private var noClone: some View {
        VStack(spacing: Spacing.s) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No Local Clone")
                .font(.headline)
            Text("This repository isn't cloned in a Plume project. Open a task in a clone of \(reviewing.reference.owner)/\(reviewing.reference.repo), or add one in Settings ▸ Projects, to read its files here.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack {
                Button("Open on GitHub", action: openFilesOnGitHub)
                    .plumeID(AccessibilityID.prFilesOpenOnGitHub, invoke: openFilesOnGitHub)
                Button("Try Again", action: retry)
                    .plumeID(AccessibilityID.prFilesRetry, invoke: retry)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: Spacing.s) {
            Text("Couldn't load the files")
                .font(.headline)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                .textSelection(.enabled)
            HStack {
                Button("Retry", action: retry)
                    .plumeID(AccessibilityID.prFilesRetry, invoke: retry)
                Button("Open on GitHub", action: openFilesOnGitHub)
                    .plumeID(AccessibilityID.prFilesOpenOnGitHub, invoke: openFilesOnGitHub)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openFilesOnGitHub() {
        if let url = URL(string: reviewing.reference.url + "/files") { NSWorkspace.shared.open(url) }
    }
}

private struct PullRequestFilesLoaded: View, ThemedView {
    @Environment(\.theme) var theme
    let reviewing: any PullRequestReviewing
    let session: PullRequestFilesSession
    let model: ReviewModel
    let candidates: [String]
    let tabID: UUID
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let detail = reviewing.detail, session.hasNewCommits(in: detail) {
                newCommitsStrip(detail)
            }
            ReviewFilesBody(model: model)
        }
        .reviewFileNavigation(model: model, isFocused: isFocused)
        .onAppear {
            model.threadContent = { [reviewing, session, directory = model.directory] id in
                AnyView(
                    PullRequestInlineThread(id: id, reviewing: reviewing, session: session)
                        .environment(\.openURL, OpenURLAction { url in
                            LinearIssueRouting.follow(url, directory: directory) ? .handled : .systemAction
                        })
                )
            }
            updateThreads()
            model.retain()
            consumePendingThread()
        }
        .onDisappear { model.release() }
        .onChange(of: model.staleComments.isEmpty, initial: true) { _, isEmpty in
            model.leadingContent = isEmpty ? nil : { [reviewing, model] in
                AnyView(
                    PullRequestStaleDrafts(reviewing: reviewing, model: model)
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, Spacing.xs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary)
                )
            }
        }
        .onChange(of: reviewing.detail?.threads) { updateThreads() }
        .onChange(of: session.shownHeadOid) { updateThreads() }
        .onChange(of: session.hidesResolved) { updateThreads() }
        .onChange(of: PullRequestFilesFocus.shared.pendingThreadID(for: tabID)) { consumePendingThread() }
    }

    private var toolbar: some View {
        HStack(spacing: Spacing.xs) {
            ReviewFileListToggle()
            ReviewLayoutSwitch()
            Text(summary)
                .font(typography.caption.font)
                .emphasis(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
                .plumeID(AccessibilityID.prFilesSummary, value: summary)
            Spacer(minLength: Spacing.xxs)
            staleDraftsButton
            hideResolvedToggle
                .fixedSize()
            ReviewCommentBar(model: model) {
                PullRequestSubmitReviewButton(reviewing: reviewing, session: session, model: model)
            }
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
    }

    @ViewBuilder
    private var staleDraftsButton: some View {
        let count = model.staleComments.count
        if count > 0 {
            let reveal = { model.revealLeadingContent() }
            Button(action: reveal) {
                Label(count == 1 ? "1 needs a new place" : "\(count) need a new place", systemImage: "exclamationmark.triangle")
                    .font(typography.caption.font)
                    .foregroundStyle(colors.attention)
            }
            .buttonStyle(.borderless)
            .fixedSize()
            .help("Show the comments that lost their place. Submit waits until each is posted, copied or deleted.")
            .plumeID(AccessibilityID.prStaleDraftsReveal, value: "\(count)", invoke: reveal)
        }
    }

    @ViewBuilder
    private var hideResolvedToggle: some View {
        let resolved = reviewing.detail.map { PullRequestFilesLogic.resolvedCount($0.threads) } ?? 0
        Toggle(resolved > 0 ? "Hide resolved (\(resolved))" : "Hide resolved", isOn: Binding(
            get: { session.hidesResolved },
            set: { session.hidesResolved = $0 }
        ))
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .font(typography.caption.font)
        .help("Hide resolved threads in the diff")
        .plumeID(
            AccessibilityID.prHideResolvedToggle,
            value: session.hidesResolved ? "on" : "off",
            invoke: { session.hidesResolved.toggle() }
        )
    }

    private var summary: String {
        switch model.phase {
        case .idle, .loading:
            return "Loading changes…"
        case .failed(let message):
            return "Couldn't list changes: \(message)"
        case .loaded:
            let added = model.files.reduce(0) { $0 + $1.addedLines }
            let removed = model.files.reduce(0) { $0 + $1.removedLines }
            let files = model.files.count == 1 ? "1 file" : "\(model.files.count) files"
            return "\(files), +\(added) −\(removed)"
        }
    }

    private func newCommitsStrip(_ detail: PullRequestDetail) -> some View {
        let reload = { session.reload(detail, candidates: candidates) }
        return HStack(spacing: Spacing.xs) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(colors.attention)
            Text(session.placementError ?? "New commits were pushed. This diff shows \(session.shownHeadOid.map { String($0.prefix(7)) } ?? "an older head").")
                .lineLimit(2)
                .truncationMode(.tail)
                .plumeID(AccessibilityID.prNewCommitsError, value: session.placementError)
            Spacer(minLength: Spacing.xs)
            Button("Reload", action: reload)
                .buttonStyle(.borderless)
                .plumeID(AccessibilityID.prNewCommitsReload, value: String(detail.headRefOid.prefix(7)), invoke: reload)
        }
        .font(.caption)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(.quaternary)
    }

    private func updateThreads() {
        guard let detail = reviewing.detail else { return }
        model.setInlineThreads(session.inlineThreads(for: detail))
    }

    private func consumePendingThread() {
        let focus = PullRequestFilesFocus.shared
        guard let id = focus.pendingThreadID(for: tabID) else { return }
        focus.setPendingThread(nil, for: tabID)
        guard let detail = reviewing.detail, let thread = detail.thread(id: id) else { return }
        if thread.isResolved, session.hidesResolved {
            session.hidesResolved = false
            updateThreads()
        }
        guard session.inlineThreads(for: detail).contains(where: { $0.id == id }) else {
            model.reveal(thread.path)
            return
        }
        model.reveal(threadID: id, in: thread.path)
        session.highlight(threadID: id)
    }
}

/// A thread in the diff, read live from the detail so a reply or a
/// resolution shows without the document rebuilding the row.
private struct PullRequestInlineThread: View, ThemedView {
    @Environment(\.theme) var theme
    let id: String
    let reviewing: any PullRequestReviewing
    let session: PullRequestFilesSession

    var body: some View {
        if let thread = reviewing.detail?.thread(id: id) {
            PullRequestThreadView(thread: thread, reviewing: reviewing, compact: true)
                .overlay {
                    RoundedRectangle(cornerRadius: CornerRadius.medium)
                        .strokeBorder(colors.attention, lineWidth: 2)
                        .opacity(session.highlightedThreadID == id ? 1 : 0)
                        .animation(.easeOut(duration: 0.3), value: session.highlightedThreadID)
                        .allowsHitTesting(false)
                }
                .padding(.leading, ReviewDocumentMetrics.gutterWidth)
                .padding(.trailing, Spacing.s)
                .padding(.vertical, Spacing.xxs)
        }
    }
}

private struct UndimmedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Opens the form that submits every written draft as one review.
private struct PullRequestSubmitReviewButton: View {
    let reviewing: any PullRequestReviewing
    let session: PullRequestFilesSession
    let model: ReviewModel

    @State private var isPresented = false

    var body: some View {
        let count = model.savedCommentCount
        Button("Submit review…") { isPresented = true }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .help(reviewing.detail?.state == .open ? "Comment, approve or request changes" : "This pull request isn't open")
            .plumeID(AccessibilityID.prSubmitReviewButton, value: "\(count)", invoke: { isPresented = true })
            .disabled(reviewing.detail?.state != .open)
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                PullRequestReviewForm(reviewing: reviewing, session: session, model: model, isPresented: $isPresented)
            }
    }
}

private struct PullRequestReviewForm: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    let reviewing: any PullRequestReviewing
    let session: PullRequestFilesSession
    let model: ReviewModel
    @Binding var isPresented: Bool

    @State private var summary = ""
    @State private var event: PullRequestReviewEvent = .comment
    @State private var isSubmitting = false
    @State private var error: String?

    private var canReview: Bool { reviewing.detail?.viewer.canReview ?? false }
    private var isAuthor: Bool {
        guard let detail = reviewing.detail, let author = detail.author else { return false }
        return author.login.caseInsensitiveCompare(detail.viewer.login) == .orderedSame
    }

    private var blocker: String? {
        if let detail = reviewing.detail, session.hasNewCommits(in: detail) {
            return "New commits were pushed. Reload the diff before you submit."
        }
        if let reason = PullRequestFilesLogic.draftBlocker(model.comments, shownHeadOid: session.shownHeadOid)
            ?? model.openEditorBlocker {
            return reason
        }
        return event.submitBlocker(body: summary, draftCount: model.writtenComments.count, canReview: canReview, isAuthor: isAuthor)
    }

    var body: some View {
        let drafts = model.writtenComments.count
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Finish your review")
                .font(.headline)
            TextEditor(text: $summary)
                .font(typography.body.font)
                .frame(width: 360, height: 90)
                .scrollContentBackground(.hidden)
                .padding(Spacing.xxs)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: CornerRadius.small))
                .overlay(RoundedRectangle(cornerRadius: CornerRadius.small).stroke(Color(nsColor: .separatorColor)))
                .overlay(alignment: .topLeading) {
                    if summary.isEmpty {
                        Text("Leave a summary (optional)")
                            .foregroundStyle(.tertiary)
                            .padding(.leading, Spacing.xxs + 5)
                            .padding(.top, Spacing.xxs)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(isSubmitting)
                .plumeID(AccessibilityID.prReviewSummaryField, value: summary, setValue: { summary = $0 })
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(PullRequestReviewEvent.allCases, id: \.self) { choice in
                    eventRow(choice)
                }
            }
            if !model.staleComments.isEmpty {
                PullRequestStaleDrafts(reviewing: reviewing, model: model)
                    .frame(width: 360, alignment: .leading)
            }
            if let error {
                Text(error)
                    .font(typography.caption.font)
                    .foregroundStyle(ChatRole.danger(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 360, alignment: .leading)
                    .plumeID(AccessibilityID.prReviewError, value: error)
            }
            HStack {
                Text(drafts == 1 ? "1 comment in the diff" : "\(drafts) comments in the diff")
                    .font(typography.caption.font)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { isPresented = false }
                    .disabled(isSubmitting)
                Button(action: submit) {
                    HStack(spacing: Spacing.xxs) {
                        if isSubmitting { ProgressView().controlSize(.mini) }
                        Text("Submit review")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .help(blocker ?? "Submit as \(event.title.lowercased())")
                .plumeID(AccessibilityID.prReviewSubmitConfirm, value: blocker ?? (isSubmitting ? "submitting" : nil), invoke: submit)
                .disabled(blocker != nil || isSubmitting)
            }
        }
        .padding(Spacing.s)
        .frame(width: 388)
        .plumeID(AccessibilityID.prReviewForm, value: event.rawValue)
    }

    private func eventRow(_ choice: PullRequestReviewEvent) -> some View {
        let reason = choice.unavailableReason(canReview: canReview, isAuthor: isAuthor)
        let select = { if reason == nil { event = choice } }
        return Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Image(systemName: event == choice ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(event == choice ? AnyShapeStyle(.tint) : AnyShapeStyle(reason == nil ? .secondary : .tertiary))
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    Text(choice.title)
                        .font(typography.body.font.weight(.medium))
                        .foregroundStyle(reason == nil ? .primary : .secondary)
                    Text(reason ?? choice.help)
                        .font(typography.caption.font)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .contentShape(.rect)
            .frame(width: 360, alignment: .leading)
        }
        // Draws its own unavailable look: the plain style's dimming leaves
        // the reason too faint to read.
        .buttonStyle(UndimmedButtonStyle())
        .plumeID(AccessibilityID.prReviewEvent, label: choice.rawValue, value: event == choice ? "selected" : "", invoke: select)
        .disabled(reason != nil || isSubmitting)
    }

    private func submit() {
        guard blocker == nil, !isSubmitting else { return }
        model.commitOpenEditors()
        let written = model.writtenComments
        guard written.allSatisfy({ $0.headOid == session.shownHeadOid && !$0.isStale }) else { return }
        let submission = PullRequestReviewSubmission(
            event: event.submissionEvent,
            body: summary.trimmingCharacters(in: .whitespacesAndNewlines),
            comments: PullRequestFilesLogic.draftThreads(written),
            commitOID: session.shownHeadOid
        )
        isSubmitting = true
        error = nil
        Task {
            defer { isSubmitting = false }
            do {
                try await reviewing.submitReview(submission)
                model.markDelivered(Set(written.map(\.id)))
                summary = ""
                event = .comment
                isPresented = false
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Drafts whose code changed in a newer head, so they have no line to sit
/// on. They never go with the review; the reader posts each one on the
/// commit it was written on, copies its text, or deletes it.
private struct PullRequestStaleDrafts: View, ThemedView {
    @Environment(\.theme) var theme
    let reviewing: any PullRequestReviewing
    let model: ReviewModel

    var body: some View {
        let stale = model.staleComments
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Label(
                stale.count == 1 ? "1 comment needs a new place — the code changed" : "\(stale.count) comments need a new place — the code changed",
                systemImage: "exclamationmark.triangle"
            )
            .font(typography.caption.font.weight(.semibold))
            .foregroundStyle(colors.attention)
            ForEach(stale) { comment in
                PullRequestStaleDraftRow(reviewing: reviewing, model: model, comment: comment)
            }
        }
        .plumeID(AccessibilityID.prStaleDrafts, value: "\(stale.count)")
    }
}

private struct PullRequestStaleDraftRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    let reviewing: any PullRequestReviewing
    let model: ReviewModel
    let comment: ReviewComment

    @State private var snippet: [DiffHunkSnippet.Line]?
    @State private var isPosting = false
    @State private var error: String?

    var body: some View {
        let label = Self.location(comment)
        let delete = { model.deleteComment(comment.id) }
        let copy = { Self.copy(comment) }
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(header)
                .font(typography.caption.font)
                .emphasis(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let snippet {
                DiffHunkSnippet(lines: snippet)
                    .padding(.vertical, Spacing.xxxs)
                    .overlay(RoundedRectangle(cornerRadius: CornerRadius.small).stroke(colors.divider))
            } else if let first = comment.quote.first {
                Text(first.trimmingCharacters(in: .whitespaces))
                    .font(.system(.caption, design: .monospaced))
                    .emphasis(.subtle)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(comment.body)
                .font(typography.body.font)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Spacing.xs) {
                if PullRequestFilesLogic.originalCommitSubmission(comment) != nil {
                    Button(action: post) {
                        HStack(spacing: Spacing.xxs) {
                            if isPosting { ProgressView().controlSize(.mini) }
                            Text("Post on Original Commit")
                        }
                    }
                    .controlSize(.small)
                    .help("Post this comment by itself on the commit it was written on. GitHub shows it as outdated.")
                    .plumeID(AccessibilityID.prStaleDraftPost, label: label, value: isPosting ? "posting" : nil, invoke: post)
                    .disabled(isPosting)
                }
                Button("Copy text", action: copy)
                    .controlSize(.small)
                    .plumeID(AccessibilityID.prStaleDraftCopy, label: label, invoke: copy)
                Button("Delete", action: delete)
                    .controlSize(.small)
                    .plumeID(AccessibilityID.prStaleDraftDelete, label: label, invoke: delete)
                    .disabled(isPosting)
            }
            if let error {
                Text(error)
                    .font(typography.caption.font)
                    .foregroundStyle(ChatRole.danger(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .plumeID(AccessibilityID.prStaleDraftError, label: label, value: error)
            }
        }
        .plumeID(AccessibilityID.prStaleDraft, label: label, value: comment.body)
        .task(id: comment.id) {
            snippet = await PullRequestFilesSession.staleSnippet(for: comment, in: model.directory)
        }
    }

    private var header: String {
        var parts = [Self.location(comment)]
        if let commit = comment.anchorOid { parts.append("on \(commit.prefix(7))") }
        let reason = comment.staleReason?.explanation ?? ReviewComment.StaleReason.codeChanged.explanation
        return parts.joined(separator: " ") + ". " + reason
    }

    private func post() {
        guard !isPosting, let submission = PullRequestFilesLogic.originalCommitSubmission(comment) else { return }
        isPosting = true
        error = nil
        let id = comment.id
        Task {
            defer { isPosting = false }
            do {
                try await reviewing.submitReview(submission)
                model.markDelivered([id])
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    static func location(_ comment: ReviewComment) -> String {
        let range = comment.lines
        let span = range.count == 1 ? "line \(range.lowerBound)" : "lines \(range.lowerBound)–\(range.upperBound)"
        return "\(comment.path), was \(span)\(comment.side == .old ? " (base)" : "")"
    }

    private static func copy(_ comment: ReviewComment) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(comment.body, forType: .string)
    }
}
