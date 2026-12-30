import SwiftUI

/// Checks, the review decision and mergeability, then Merge and Close for an
/// open pull request, or a banner for a finished one.
struct PullRequestMergeBox: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.pullRequestFailureReporter) private var reporter

    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing

    @State private var showsChecks = false
    @State private var chosenMethod: MergeMethod?
    @State private var pendingMerge: MergeMethod?
    @State private var isMerging = false
    @State private var isClosing = false

    private var state: MergeBoxState { MergeBoxState(detail) }
    private var method: MergeMethod? {
        chosenMethod.flatMap { state.methods.contains($0) ? $0 : nil } ?? state.methods.first
    }

    var body: some View {
        let state = state
        VStack(alignment: .leading, spacing: 0) {
            if let banner = state.banner {
                bannerView(banner)
                if state.canReopen {
                    Divider()
                    actions(state)
                }
            } else {
                // The sidebar already says when there are none.
                if !detail.checks.isEmpty {
                    checksSection
                    Divider()
                }
                statusLine(state.reviewLine)
                if let mergeLine = state.mergeLine {
                    Divider()
                    statusLine(mergeLine)
                }
                Divider()
                actions(state)
            }
        }
        .pullRequestCard()
        .confirmationDialog(
            pendingMerge.map { "\($0.buttonTitle) #\(detail.reference.number)?" } ?? "",
            isPresented: Binding(get: { pendingMerge != nil }, set: { if !$0 { pendingMerge = nil } })
        ) {
            if let pendingMerge {
                Button(pendingMerge.buttonTitle) { merge(pendingMerge) }
                Button("Cancel", role: .cancel) { self.pendingMerge = nil }
            }
        } message: {
            Text("\(detail.headRefName) merges into \(detail.baseRefName).")
        }
        .plumeMenuItem(AccessibilityID.prMergeConfirm, isPresent: pendingMerge != nil) {
            if let pendingMerge { merge(pendingMerge) }
        }
        .plumeMenuItem(AccessibilityID.prMergeCancel, isPresent: pendingMerge != nil) { pendingMerge = nil }
    }

    private func bannerView(_ banner: MergeBoxState.Banner) -> some View {
        let glyph = PullRequestChipContent.finishedGlyph(banner == .merged ? .merged : .closed)
        return HStack(spacing: Spacing.xs) {
            if let glyph { PullRequestGlyphImage(glyph: glyph).font(typography.bodyLarge.font) }
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Text(banner == .merged ? "Merged" : "Closed")
                    .font(typography.body.semibold)
                Text(banner == .merged
                     ? "\(detail.headRefName) was merged into \(detail.baseRefName)."
                     : "This pull request was closed without merging.")
                    .font(typography.caption.font)
                    .emphasis(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.s)
    }

    private var checksSection: some View {
        let summary = ChecksSummary(detail.checks)
        let toggle = { showsChecks.toggle() }
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            Button(action: toggle) {
                HStack {
                    PullRequestChecksSummaryLine(summary: summary)
                    Spacer(minLength: 0)
                    if summary.total > 0 {
                        Text(showsChecks ? "Hide all checks" : "Show all checks")
                            .font(typography.caption.font)
                            .foregroundStyle(colors.selection)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .plumeID(AccessibilityID.prChecksSummary, label: "merge-box", value: summary.countText, invoke: toggle)
            .disabled(summary.total == 0)
            if showsChecks {
                PullRequestChecksList(checks: detail.checks)
                    .padding(.leading, Spacing.l)
            }
        }
        .padding(Spacing.s)
    }

    private func statusLine(_ line: MergeBoxState.StatusLine) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: line.tone.symbol)
                .foregroundStyle(line.tone.glyphTint.color(for: colorScheme))
            Text(line.text).emphasis(.primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
    }

    private func actions(_ state: MergeBoxState) -> some View {
        HStack(spacing: Spacing.xs) {
            if detail.state == .open {
                mergeControl(state)
            }
            Spacer(minLength: 0)
            if state.canClose {
                Button(action: close) {
                    HStack(spacing: Spacing.xxs) {
                        if isClosing { ProgressView().controlSize(.mini) }
                        Text("Close Pull Request")
                    }
                }
                .plumeID(AccessibilityID.prCloseButton, invoke: close)
                .disabled(isClosing)
            }
            if state.canReopen {
                Button(action: reopen) {
                    HStack(spacing: Spacing.xxs) {
                        if isClosing { ProgressView().controlSize(.mini) }
                        Text("Reopen Pull Request")
                    }
                }
                .plumeID(AccessibilityID.prReopenButton, invoke: reopen)
                .disabled(isClosing)
            }
        }
        .padding(Spacing.s)
    }

    @ViewBuilder
    private func mergeControl(_ state: MergeBoxState) -> some View {
        let method = method ?? .merge
        let request = { pendingMerge = method }
        HStack(spacing: 0) {
            Button(action: request) {
                HStack(spacing: Spacing.xxs) {
                    if isMerging { ProgressView().controlSize(.mini) }
                    Text(method.buttonTitle)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(ChatRole.success(for: colorScheme))
            .help(state.disabledReason ?? "\(method.menuTitle) into \(detail.baseRefName)")
            .plumeID(AccessibilityID.prMergeButton, value: method.rawValue, invoke: request)
            .disabled(!state.canMerge || isMerging)
            if state.methods.count > 1 {
                Menu {
                    ForEach(state.methods, id: \.self) { candidate in
                        Button {
                            chosenMethod = candidate
                        } label: {
                            if candidate == method {
                                Label(candidate.menuTitle, systemImage: "checkmark")
                            } else {
                                Text(candidate.menuTitle)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.leading, Spacing.xs)
                .help("Choose how to merge")
                .plumeMenuItems(AccessibilityID.prMergeMethod, state.methods, label: \.rawValue) { chosenMethod = $0 }
                .disabled(!state.canMerge || isMerging)
            }
        }
        .help(state.disabledReason ?? "")
    }

    private func merge(_ method: MergeMethod) {
        pendingMerge = nil
        performPullRequestWrite(isWorking: $isMerging, reporter: reporter) {
            try await reviewing.merge(method: method)
        }
    }

    private func close() {
        performPullRequestWrite(isWorking: $isClosing, reporter: reporter) {
            try await reviewing.close()
        }
    }

    private func reopen() {
        performPullRequestWrite(isWorking: $isClosing, reporter: reporter) {
            try await reviewing.reopen()
        }
    }
}

/// A comment on the conversation. ⌘↩ sends.
struct PullRequestCommentComposer: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let reviewing: any PullRequestReviewing

    @State private var isSending = false
    @State private var error: String?

    private var drafts: PullRequestDrafts { .forPullRequest(reviewing.reference) }

    private var text: String { drafts.comment }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: Bindable(drafts).comment)
                    .font(typography.body.font)
                    .scrollContentBackground(.hidden)
                    .padding(Spacing.xs)
                    .frame(minHeight: 80, maxHeight: 240)
                    .fixedSize(horizontal: false, vertical: true)
                    .plumeID(AccessibilityID.prCommentField, value: text, setValue: { [drafts] in drafts.comment = $0 })
                    .disabled(isSending)
                if text.isEmpty {
                    Text("Leave a comment")
                        .font(typography.body.font)
                        .emphasis(.subtle)
                        .padding(.horizontal, Spacing.xs + 5)
                        .padding(.vertical, Spacing.xs)
                        .allowsHitTesting(false)
                }
            }
            .background(colors.surface(.backgroundTint).opacity(0.4), in: .rect(cornerRadius: CornerRadius.medium))
            .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium).strokeBorder(colors.divider))
            HStack(spacing: Spacing.xs) {
                if let error {
                    Text(error)
                        .font(typography.caption.font)
                        .foregroundStyle(ChatRole.danger(for: colorScheme))
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button(action: send) {
                    HStack(spacing: Spacing.xxs) {
                        if isSending { ProgressView().controlSize(.mini) }
                        Text("Comment")
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .help("Comment (⌘↩)")
                .plumeID(AccessibilityID.prCommentSend, invoke: send)
                .disabled(isSending || trimmed.isEmpty)
            }
        }
    }

    private func send() {
        let body = trimmed
        guard !body.isEmpty else { return }
        error = nil
        performPullRequestWrite(isWorking: $isSending, reporter: nil, onFailure: { error = $0 }) {
            try await reviewing.addComment(body)
        } onSuccess: { [drafts] in
            drafts.comment = ""
        }
    }
}
