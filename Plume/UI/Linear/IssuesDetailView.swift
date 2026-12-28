import AppKit
import SwiftUI

struct IssuesDetailView: View, ThemedView {
    @Environment(\.theme) var theme

    @Bindable var state: IssueDetailState
    let detail: LinearBrowserDetail
    let directory: String?
    let resolveIssue: (LinearBrowserIssue) -> LinearIssue
    let startSession: (LinearIssue) -> Void
    let openIssue: (LinearBrowserIssue) -> Void

    @Environment(\.openURL) private var openURL
    @FocusState private var editingComment: Bool
    private var issue: LinearIssue { resolveIssue(detail.row) }

    var body: some View {
        VStack(spacing: 0) {
            actions.padding(.horizontal, Spacing.base).padding(.vertical, Spacing.s)
            if let error = state.saveError {
                Text(error).foregroundStyle(.red).padding(.horizontal)
                    .plumeID("issues-error", label: "Save", value: error)
            }
            GeometryReader { geometry in
                let stacked = geometry.size.width < 500
                let narrow = geometry.size.width < 600
                ScrollView {
                    HStack(alignment: .top, spacing: narrow ? Spacing.base : Spacing.xl) {
                        VStack(alignment: .leading, spacing: Spacing.base) {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                Text(issue.title)
                                    .font(.title.bold())
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                if stacked { properties(.header) }
                            }
                            if let description = detail.description, !description.isEmpty {
                                IssueMarkdownView(source: description)
                                    .plumeID("issues-description", value: description)
                            }
                            if !detail.links.isEmpty { links }
                            if stacked { properties(.stacked) }
                            Divider().padding(.top, Spacing.xs)
                            IssueActivityView(detail: detail)
                            composer
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if !stacked {
                            properties(.sidebar)
                                .frame(width: min(290, geometry.size.width * 0.3), alignment: .leading)
                        }
                    }
                    .padding(narrow ? Spacing.base : Spacing.l)
                    .frame(maxWidth: 1150)
                    .frame(maxWidth: .infinity)
                }
            }
            .environment(\.openURL, OpenURLAction { [isFixture = state.isFixture, directory] url in
                if LinearIssueRouting.follow(url, directory: directory) { return .handled }
                guard !isFixture, Self.webURL(url.absoluteString) != nil else { return .discarded }
                return .systemAction
            })
        }
        .plumeID("issues-detail", label: issue.identifier, value: issue.title)
    }

    private func properties(_ placement: IssuePropertiesView.Placement) -> some View {
        IssuePropertiesView(
            detail: detail, resolveIssue: resolveIssue, saving: state.saving || state.loading,
            placement: placement, update: state.update, openIssue: openIssue
        )
    }

    private var actions: some View {
        HStack(spacing: Spacing.s) {
            Text(issue.identifier).font(.headline).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            refreshButton
            Button("Open in Linear", systemImage: "arrow.up.forward.square", action: openExternally)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Open in Linear")
                .plumeID("issues-open-in-linear", value: issue.url, invoke: openExternally)
                .disabled(state.isFixture || Self.webURL(issue.url) == nil)
            Button("Start Session", systemImage: "plus", action: start)
                .buttonStyle(.borderedProminent)
                .plumeID("issues-start-session-button", label: issue.identifier, invoke: start)
        }
    }

    private var refreshButton: some View {
        let title = state.refreshing ? "Refreshing Issue" : "Refresh Issue"
        return Button(action: state.refresh) {
            Image(systemName: "arrow.clockwise")
                .opacity(state.refreshing ? 0 : 1)
                .overlay {
                    if state.refreshing {
                        ProgressView().controlSize(.mini).accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .help(title)
        .plumeID("issues-refresh-detail", value: state.refreshing ? "refreshing" : nil, invoke: state.refresh)
        .disabled(state.loading || state.refreshing || state.saving)
    }

    private func start() { startSession(issue) }

    private nonisolated static func webURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return url
    }

    private func openExternally() {
        if let url = Self.webURL(issue.url) { openURL(url) }
    }

    private var links: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(detail.links.indices, id: \.self) { index in
                let link = detail.links[index]
                let url = Self.webURL(link.url)
                let open: () -> Void = {
                    if let url, !LinearIssueRouting.follow(url, directory: directory) { openURL(url) }
                }
                Button(link.title, systemImage: "link", action: open)
                    .buttonStyle(.link)
                    .tint(colors.selection)
                    .foregroundStyle(colors.selection)
                    .help(link.url)
                    .plumeID("issues-link", label: link.title, value: link.url, invoke: open)
                    .disabled(state.isFixture || url == nil)
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom) {
            TextField("Add a comment…", text: $state.draft, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .padding(.vertical, Spacing.xxs)
                .focused($editingComment)
                .plumeID(
                    "issues-comment-field", value: state.draft,
                    invoke: { editingComment = true }, setValue: { state.draft = $0 }
                )
            Button("Post", action: state.post)
                .plumeID("issues-post-comment", invoke: state.post)
                .disabled(state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(Spacing.s)
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.large).strokeBorder(.primary.opacity(0.14)))
        .disabled(state.saving || state.loading)
    }
}

struct IssueMarkdownView: View, ThemedView {
    @Environment(\.theme) var theme
    let source: String

    var body: some View {
        MarkdownView(blocks: MarkdownCache.blocks(for: source).map { $0.mappingInline(Self.linkingURLs) })
            .environment(\.markdownLinkUnderlineColor, colors.selection)
    }

    static func linkingURLs(_ source: String) -> String {
        let ranges = MarkdownHighlighter.bareLinkRanges(in: source)
        guard !ranges.isEmpty else { return source }
        let result = NSMutableString(string: source)
        for match in ranges.reversed() where match.range == match.url {
            result.replaceCharacters(in: match.url, with: "<\(result.substring(with: match.url))>")
        }
        return result as String
    }
}
