import AppKit
import SwiftUI

/// A review tab showing one pull request: a header, and the overview or the
/// files beneath it.
struct PullRequestTabView: View {
    let tab: TaskTab
    let reference: PullRequestReference
    let directory: String?
    /// Folders that may hold a clone for the Files view, the tab's own first.
    let candidates: [String]
    let isFocused: Bool

    /// Fetched from the registries on appear, not in `body`, since making
    /// one can write observable state.
    @State private var reviewing: (any PullRequestReviewing)?
    @State private var files: PullRequestFilesSession?

    var body: some View {
        Group {
            if let reviewing, let files {
                PullRequestTabContent(
                    tabID: tab.id, reviewing: reviewing, files: files,
                    directory: directory, candidates: candidates, isFocused: isFocused
                )
            } else {
                Color.clear
            }
        }
        .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
        .plumeID(AccessibilityID.reviewTab, value: reference.shorthand)
        .onAppear {
            if reviewing == nil {
                reviewing = PullRequestReviewRegistry.shared.reviewing(for: reference, directory: directory)
            }
            if files == nil {
                files = PullRequestFilesRegistry.shared.session(for: reference)
            }
        }
    }
}

private struct PullRequestTabContent: View {
    @Environment(\.openSettings) private var openSettings
    let tabID: UUID
    let reviewing: any PullRequestReviewing
    let files: PullRequestFilesSession
    let directory: String?
    let candidates: [String]
    let isFocused: Bool

    private var mode: ReviewMode { ReviewModeStore.shared.mode(for: tabID) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            if reviewing.detail == nil { await reviewing.refresh() }
        }
        .onAppear { reviewing.setActive(true) }
        .onDisappear { reviewing.setActive(false) }
    }

    @ViewBuilder
    private var content: some View {
        if reviewing.detail != nil {
            VStack(spacing: 0) {
                if case .failed(let message) = reviewing.state {
                    refreshFailureStrip(message)
                }
                switch mode {
                case .overview:
                    PullRequestOverview(reviewing: reviewing, directory: directory, onOpenThread: openThread, onShowFiles: showFiles)
                case .files:
                    PullRequestFilesView(reviewing: reviewing, session: files, candidates: candidates, tabID: tabID, isFocused: isFocused)
                }
            }
        } else {
            noDetailContent
        }
    }

    private func refreshFailureStrip(_ message: String) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Couldn't refresh: \(message)")
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: Spacing.xs)
            Button("Retry", action: refresh)
                .buttonStyle(.borderless)
                .disabled(reviewing.isRefreshing)
                .plumeID(AccessibilityID.prRetryButton, invoke: refresh)
        }
        .font(.caption)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(.quaternary)
        .plumeID(AccessibilityID.prRefreshFailureStrip, value: message)
    }

    private func showFiles() {
        ReviewModeStore.shared.setMode(.files, for: tabID)
    }

    private func openThread(_ thread: PullRequestDetail.ReviewThread) {
        PullRequestFilesFocus.shared.setPendingThread(thread.id, for: tabID)
        ReviewModeStore.shared.setMode(.files, for: tabID)
    }

    @ViewBuilder
    private var noDetailContent: some View {
        switch reviewing.state {
        case .loading, .loaded:
            ProgressView("Loading \(reviewing.reference.shorthand)…")
        case .failed(let message):
            VStack(spacing: Spacing.s) {
                Text("Couldn't load \(reviewing.reference.shorthand)")
                    .font(.headline)
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Retry", action: refresh)
                    .plumeID(AccessibilityID.prRetryButton, invoke: refresh)
                    .disabled(reviewing.isRefreshing)
            }
            .padding(Spacing.l)
        }
    }

    private var header: some View {
        HStack(spacing: Spacing.xs) {
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                HStack(spacing: Spacing.xs) {
                    Text(reviewing.detail?.title ?? "\(reviewing.reference.owner)/\(reviewing.reference.repo)")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .plumeID(AccessibilityID.prTabTitle, value: reviewing.detail?.title)
                    Text(verbatim: "#\(reviewing.reference.number)")
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if let detail = reviewing.detail {
                    HStack(spacing: Spacing.xs) {
                        PullRequestStateBadge(state: detail.state, isDraft: detail.isDraft)
                        if detail.state == .open { statusGlyphs(detail) }
                        HStack(spacing: Spacing.xxs) {
                            Text(detail.headRefName).truncationMode(.middle)
                            Text(verbatim: "→").fixedSize()
                            Text(detail.baseRefName).truncationMode(.middle)
                        }
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        if let author = detail.author {
                            Text(author.login)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(-1)
                        }
                    }
                }
            }
            Spacer(minLength: Spacing.xs)
            Picker("Mode", selection: modeBinding) {
                ForEach(ReviewMode.allCases, id: \.self) { mode in
                    Text(title(for: mode)).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .plumeID(
                AccessibilityID.prModeSwitch,
                value: mode.rawValue,
                setValue: { raw in ReviewMode(rawValue: raw).map { ReviewModeStore.shared.setMode($0, for: tabID) } }
            )
            Button(action: refresh) {
                if reviewing.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .help("Refresh")
            .plumeID(AccessibilityID.prRefreshButton, invoke: refresh)
            .disabled(reviewing.isRefreshing)
            Menu {
                Button("Open on GitHub", action: openOnGitHub)
                Button("Always Open PRs In…", action: openProjectsSettings)
                #if DEBUG
                FakeGitHubMenuSection(reviewing: reviewing)
                #endif
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .plumeMenuItem(AccessibilityID.prOpenOnGitHub, invoke: openOnGitHub)
            .plumeMenuItem(AccessibilityID.prAlwaysOpenIn, invoke: openProjectsSettings)
            #if DEBUG
            .fakeGitHubMenuItems(reviewing)
            #endif
            .plumeID(AccessibilityID.prMoreMenu)
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
    }

    @ViewBuilder
    private func statusGlyphs(_ detail: PullRequestDetail) -> some View {
        let glyphs = [
            PullRequestChipContent.checkGlyph(detail.checkRollup),
            PullRequestChipContent.reviewGlyph(detail.reviewDecision, hasReviewers: !detail.reviewers.isEmpty),
        ].compactMap { $0 }
        ForEach(Array(glyphs.enumerated()), id: \.offset) { _, glyph in
            PullRequestGlyphImage(glyph: glyph)
                .help(glyph.label)
        }
    }

    /// The Files segment counts the pending review's drafts.
    private func title(for mode: ReviewMode) -> String {
        let drafts = files.model?.savedCommentCount ?? 0
        return mode == .files && drafts > 0 ? "\(mode.title) · \(drafts)" : mode.title
    }

    private var modeBinding: Binding<ReviewMode> {
        Binding(
            get: { ReviewModeStore.shared.mode(for: tabID) },
            set: { ReviewModeStore.shared.setMode($0, for: tabID) }
        )
    }

    private func refresh() {
        Task { await reviewing.refresh() }
    }

    private func openOnGitHub() {
        let url = reviewing.detail?.url ?? URL(string: reviewing.reference.url)
        if let url { NSWorkspace.shared.open(url) }
    }

    private func openProjectsSettings() {
        UserDefaults.standard.set(SettingsPane.projects.rawValue, forKey: SettingsPane.selectionKey)
        openSettings()
    }
}

/// Open, Draft, Merged or Closed, with the sidebar's glyph for it.
struct PullRequestStateBadge: View {
    let state: PullRequestState
    let isDraft: Bool

    private var glyph: PullRequestGlyph {
        PullRequestChipContent.finishedGlyph(state) ?? (isDraft ? PullRequestChipContent.draft : PullRequestChipContent.open)
    }

    var body: some View {
        HStack(spacing: Spacing.xxs) {
            PullRequestGlyphImage(glyph: glyph)
            Text(ReferenceChipTooltip.stateLabel(state, isDraft: isDraft))
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xxxs)
        .background(.quaternary, in: Capsule())
    }
}
