import SwiftUI

/// One review thread: its location, the end of its diff hunk, its comments,
/// and a reply field with Resolve. A resolved thread folds to its header.
///
/// Sized by its content alone, so the Files diff can host it in a table
/// cell as well as the Overview in a scroll view.
struct PullRequestThreadView: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pullRequestFailureReporter) private var reporter

    let thread: PullRequestDetail.ReviewThread
    let reviewing: any PullRequestReviewing
    /// Drops the diff hunk, for a host that already shows the lines.
    var compact = false
    var onOpenThread: (PullRequestDetail.ReviewThread) -> Void = { _ in }

    @State private var isReplying = false
    @State private var isResolving = false
    @State private var inlineError: String?

    private var drafts: PullRequestDrafts { .forPullRequest(reviewing.reference) }

    private var expanded: Bool { drafts.isExpanded(thread.id) ?? !(thread.isResolved || thread.isCollapsed) }

    private var reply: String { drafts.reply(toThread: thread.id) }

    private var replyBinding: Binding<String> {
        let drafts = drafts
        let id = thread.id
        return Binding { drafts.reply(toThread: id) } set: { drafts.setReply($0, toThread: id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if expanded {
                Divider()
                if !compact {
                    hunk
                }
                VStack(alignment: .leading, spacing: Spacing.s) {
                    ForEach(thread.comments) { comment in
                        PullRequestCommentBody(comment: comment, avatarSize: 18)
                    }
                    footer
                }
                .padding(Spacing.s)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(colors.surface(.backgroundTint).opacity(0.35), in: .rect(cornerRadius: CornerRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium).strokeBorder(colors.divider, lineWidth: 1))
        .plumeID(AccessibilityID.prThread, label: thread.id, value: thread.plumeStateValue)
    }

    private var header: some View {
        HStack(spacing: Spacing.xs) {
            Button(action: toggle) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .frame(width: 12)
                    .emphasis(.subtle)
            }
            .buttonStyle(.borderless)
            .help(expanded ? "Collapse" : "Expand")
            .plumeID(AccessibilityID.prThreadToggle, label: thread.id, value: expanded ? "expanded" : "collapsed", invoke: toggle)

            Button(action: open) {
                Text(thread.locationText)
                    .font(typography.caption.mono)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .emphasis(.primary)
            }
            .buttonStyle(.borderless)
            .help("Show in Files")
            .plumeID(AccessibilityID.prThreadOpen, label: thread.id, invoke: open)

            if thread.isOutdated { tag("Outdated", tint: .attention) }
            if thread.isResolved { tag("Resolved", tint: .success) }
            Spacer(minLength: Spacing.xxs)
            if !expanded {
                Text("\(thread.comments.count) \(thread.comments.count == 1 ? "comment" : "comments")")
                    .font(typography.caption.font)
                    .emphasis(.subtle)
            }
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xs)
    }

    private func tag(_ text: String, tint: PullRequestGlyph.Tint) -> some View {
        Text(text)
            .font(typography.caption.medium)
            .foregroundStyle(tint.color(for: colorScheme))
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxxs)
            .overlay(Capsule().strokeBorder(colors.divider))
    }

    @ViewBuilder
    private var hunk: some View {
        let lines = DiffHunkTail.lines(thread.diffHunk)
        if !lines.isEmpty {
            DiffHunkSnippet(lines: lines.map { DiffHunkSnippet.Line(text: $0.text, kind: $0.kind) })
                .padding(.vertical, Spacing.xxs)
            Divider()
        }
    }

    @ViewBuilder
    private var footer: some View {
        if thread.viewerCanReply || thread.viewerCanResolve {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if thread.viewerCanReply {
                    TextField("Reply…", text: replyBinding, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...8)
                        .onSubmit(sendReply)
                        .plumeID(AccessibilityID.prThreadReplyField, label: thread.id, value: reply, setValue: { replyBinding.wrappedValue = $0 })
                        .disabled(isReplying)
                }
                HStack(spacing: Spacing.xs) {
                    if thread.viewerCanResolve {
                        Button(action: toggleResolved) {
                            HStack(spacing: Spacing.xxs) {
                                if isResolving { ProgressView().controlSize(.mini) }
                                Text(thread.isResolved ? "Unresolve" : "Resolve")
                            }
                        }
                        .controlSize(.small)
                        .plumeID(AccessibilityID.prThreadResolve, label: thread.id, value: thread.isResolved ? "resolved" : "open", invoke: toggleResolved)
                        .disabled(isResolving)
                    }
                    Spacer(minLength: 0)
                    if thread.viewerCanReply {
                        Button(action: sendReply) {
                            HStack(spacing: Spacing.xxs) {
                                if isReplying { ProgressView().controlSize(.mini) }
                                Text("Reply")
                            }
                        }
                        .controlSize(.small)
                        .plumeID(AccessibilityID.prThreadReplySend, label: thread.id, invoke: sendReply)
                        .disabled(isReplying || trimmedReply.isEmpty)
                    }
                }
                if let inlineError {
                    Text(inlineError)
                        .font(typography.caption.font)
                        .foregroundStyle(ChatRole.danger(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var trimmedReply: String { reply.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func toggle() { drafts.setExpanded(!expanded, thread: thread.id) }

    private func open() { onOpenThread(thread) }

    private func sendReply() {
        let body = trimmedReply
        guard !body.isEmpty else { return }
        let id = thread.id
        inlineError = nil
        performPullRequestWrite(isWorking: $isReplying, reporter: reporter, onFailure: showInline) {
            try await reviewing.reply(toThread: id, body: body)
        } onSuccess: { [drafts] in
            drafts.setReply("", toThread: id)
        }
    }

    private func toggleResolved() {
        let resolve = !thread.isResolved
        let id = thread.id
        inlineError = nil
        performPullRequestWrite(isWorking: $isResolving, reporter: reporter, onFailure: showInline) {
            try await reviewing.setResolved(resolve, thread: id)
        } onSuccess: { [drafts] in
            drafts.setExpanded(!resolve, thread: id)
        }
    }

    /// Inside the Overview the banner carries the message; elsewhere it shows here.
    private func showInline(_ message: String) {
        if reporter == nil { inlineError = message }
    }
}
