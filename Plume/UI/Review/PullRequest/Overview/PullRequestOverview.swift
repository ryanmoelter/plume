import SwiftUI

/// A pull request's description, timeline with every review's threads in
/// place, merge box and comment composer, beside a sidebar of reviewers,
/// assignees, labels, checks and details.
struct PullRequestOverview: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let reviewing: any PullRequestReviewing
    let directory: String?
    var onOpenThread: (PullRequestDetail.ReviewThread) -> Void = { _ in }
    var onShowFiles: () -> Void = {}

    static let mainColumnMaxWidth: CGFloat = 760
    static let sidebarWidth: CGFloat = 240
    /// Below this the sidebar moves above the timeline.
    static let sideBySideMinimumWidth: CGFloat = 720

    @State private var width: CGFloat = 1000
    @State private var bannerMessage: String?

    init(
        reviewing: any PullRequestReviewing,
        directory: String?,
        onOpenThread: @escaping (PullRequestDetail.ReviewThread) -> Void = { _ in },
        onShowFiles: @escaping () -> Void = {}
    ) {
        self.reviewing = reviewing
        self.directory = directory
        self.onOpenThread = onOpenThread
        self.onShowFiles = onShowFiles
    }

    var body: some View {
        ScrollView {
            if let detail = reviewing.detail {
                content(detail)
                    .padding(Spacing.base)
                    .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .safeAreaInset(edge: .top, spacing: 0) { banner }
        .environment(\.pullRequestFailureReporter, PullRequestFailureReporter { bannerMessage = $0 })
        .chatLinkHandling(directory: directory.map { URL(fileURLWithPath: $0) })
        .plumeID(AccessibilityID.prOverview, value: reviewing.detail.map { "\($0.timeline.count) items" })
    }

    @ViewBuilder
    private func content(_ detail: PullRequestDetail) -> some View {
        if width >= Self.sideBySideMinimumWidth {
            HStack(alignment: .top, spacing: Spacing.l) {
                mainColumn(detail)
                    .frame(maxWidth: Self.mainColumnMaxWidth, alignment: .leading)
                PullRequestOverviewSidebar(detail: detail, reviewing: reviewing, onShowFiles: onShowFiles)
                    .frame(width: Self.sidebarWidth, alignment: .leading)
            }
        } else {
            VStack(alignment: .leading, spacing: Spacing.base) {
                PullRequestOverviewSidebar(detail: detail, reviewing: reviewing, isCompact: true, onShowFiles: onShowFiles)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.s)
                    .pullRequestCard()
                mainColumn(detail)
            }
            .frame(maxWidth: Self.mainColumnMaxWidth, alignment: .leading)
        }
    }

    private func mainColumn(_ detail: PullRequestDetail) -> some View {
        VStack(alignment: .leading, spacing: Spacing.base) {
            description(detail)
            PullRequestTimeline(detail: detail, reviewing: reviewing, onOpenThread: onOpenThread)
            PullRequestMergeBox(detail: detail, reviewing: reviewing)
            if detail.viewer.canComment {
                PullRequestCommentComposer(reviewing: reviewing)
            }
        }
    }

    private func description(_ detail: PullRequestDetail) -> some View {
        let isEmpty = detail.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            PullRequestAuthorLine(author: detail.author, phrase: "opened this", date: detail.createdAt)
            if isEmpty {
                Text("No description provided.")
                    .italic()
                    .emphasis(.subtle)
            } else {
                MarkdownView(detail.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.markdownSourceTrust, .forge)
                    .environment(\.markdownHeadingDemotion, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.s)
        .pullRequestCard()
        .plumeID(AccessibilityID.prDescription, value: isEmpty ? "empty" : "\(detail.body.count) characters")
    }

    @ViewBuilder
    private var banner: some View {
        if let message = bannerMessage {
            let dismiss = { bannerMessage = nil }
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(ChatRole.danger(for: colorScheme))
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
                .plumeID(AccessibilityID.prErrorDismiss, invoke: dismiss)
            }
            .font(typography.caption.font)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xs)
            .background(ChatRole.danger(for: colorScheme).opacity(0.12))
            .overlay(alignment: .bottom) { Divider() }
            .plumeID(AccessibilityID.prErrorBanner, value: message)
        }
    }
}

#if DEBUG
#Preview {
    PullRequestOverview(reviewing: FakeGitHub.previewReviewing(), directory: nil)
        .frame(width: 1040, height: 800)
}
#endif
