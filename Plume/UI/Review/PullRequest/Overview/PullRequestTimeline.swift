import SwiftUI

/// The conversation, oldest first, with every review's threads in place.
struct PullRequestTimeline: View, ThemedView {
    @Environment(\.theme) var theme

    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing
    let onOpenThread: (PullRequestDetail.ReviewThread) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: Spacing.s) {
            if detail.isTimelineTruncated || detail.areThreadsTruncated {
                HStack(spacing: Spacing.xs) {
                    Text("Earlier activity isn't shown.")
                        .emphasis(.secondary)
                    Button("View on GitHub") { NSWorkspace.shared.open(detail.url) }
                        .buttonStyle(.link)
                        .plumeID(AccessibilityID.prTimelineTruncated)
                }
                .font(typography.caption.font)
            }
            ForEach(TimelineRow.rows(detail.timeline)) { row in
                rowView(row)
            }
            let unattached = detail.unattachedThreads
            if !unattached.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text("Other threads")
                        .font(typography.caption.semibold)
                        .emphasis(.secondary)
                    ForEach(unattached) { thread in
                        PullRequestThreadView(thread: thread, reviewing: reviewing, onOpenThread: onOpenThread)
                    }
                }
                .padding(.top, Spacing.xs)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: TimelineRow) -> some View {
        switch row {
        case .item(let item):
            itemView(item)
                .plumeID(AccessibilityID.prTimelineItem, label: item.id, value: Self.kind(item))
        case .events(let events):
            TimelineEventLine(events: events)
                .plumeID(AccessibilityID.prTimelineItem, label: events.first?.id, value: "event")
        }
    }

    @ViewBuilder
    private func itemView(_ item: PullRequestDetail.TimelineItem) -> some View {
        switch item {
        case .comment(let comment):
            PullRequestCommentBody(comment: comment)
                .padding(Spacing.s)
                .pullRequestCard()
        case .review(let review):
            ReviewCard(review: review, detail: detail, reviewing: reviewing, onOpenThread: onOpenThread)
        case .commits(let commits):
            CommitList(commits: commits)
        case .event(let event):
            TimelineEventLine(events: [event])
        }
    }

    private static func kind(_ item: PullRequestDetail.TimelineItem) -> String {
        switch item {
        case .comment: "comment"
        case .review: "review"
        case .commits: "commits"
        case .event: "event"
        }
    }
}

private struct ReviewCard: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let review: PullRequestDetail.Review
    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing
    let onOpenThread: (PullRequestDetail.ReviewThread) -> Void

    var body: some View {
        let glyph = ReviewStatePresentation.glyph(review.state)
        let threads = review.threadIDs.compactMap(detail.thread(id:))
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xs) {
                PullRequestGlyphImage(glyph: glyph)
                    .font(typography.body.font)
                PullRequestAuthorLine(
                    author: review.author,
                    phrase: ReviewStatePresentation.verb(review.state),
                    date: review.submittedAt
                )
                Spacer(minLength: 0)
                Text(glyph.label)
                    .font(typography.caption.medium)
                    .foregroundStyle(glyph.tint.color(for: colorScheme))
            }
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xs)
            .background(headerWash(glyph.tint))
            if !review.body.isEmpty || !threads.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: Spacing.s) {
                    if !review.body.isEmpty {
                        MarkdownView(review.body)
                            .fixedSize(horizontal: false, vertical: true)
                            .environment(\.markdownSourceTrust, .forge)
                    }
                    ForEach(threads) { thread in
                        PullRequestThreadView(thread: thread, reviewing: reviewing, onOpenThread: onOpenThread)
                    }
                }
                .padding(Spacing.s)
            }
        }
        .pullRequestCard()
        .plumeID(AccessibilityID.prReviewCard, label: review.id, value: ReviewStatePresentation.plumeValue(review.state))
    }

    private func headerWash(_ tint: PullRequestGlyph.Tint) -> Color {
        switch tint {
        case .success: ChatRole.success(for: colorScheme).opacity(0.10)
        case .danger, .conflict: ChatRole.danger(for: colorScheme).opacity(0.10)
        case .attention: ChatRole.warning(for: colorScheme).opacity(0.10)
        case .merged, .neutral: .clear
        }
    }
}

private struct CommitList: View, ThemedView {
    @Environment(\.theme) var theme

    let commits: [PullRequestDetail.Commit]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "arrow.up.circle")
                    .emphasis(.subtle)
                    .frame(width: 16)
                Text("\(commits.first?.author?.login ?? "Someone") added \(commits.count) \(commits.count == 1 ? "commit" : "commits")")
                    .emphasis(.secondary)
                if let date = commits.first?.date {
                    RelativeTimeText(date: date).emphasis(.subtle)
                }
            }
            ForEach(commits) { commit in
                HStack(spacing: Spacing.xs) {
                    Color.clear.frame(width: 16, height: 1)
                    Text(commit.abbreviatedOid)
                        .font(typography.caption.mono)
                        .emphasis(.subtle)
                    Text(commit.messageHeadline)
                        .emphasis(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: Spacing.xxs)
                    if let rollup = commit.checkRollup, let glyph = PullRequestChipContent.checkGlyph(rollup) {
                        PullRequestGlyphImage(glyph: glyph)
                    }
                }
            }
        }
        .font(typography.caption.font)
        .padding(.horizontal, Spacing.xxs)
    }
}

/// One line for one event, or several by one actor in the same minute.
private struct TimelineEventLine: View, ThemedView {
    @Environment(\.theme) var theme

    let events: [PullRequestDetail.Event]

    var body: some View {
        let phrases = events.map(TimelineEventPhrase.phrase(for:))
        let startsClause = phrases.indices.map { index in
            index == 0 || phrases[index].verb != phrases[index - 1].verb || phrases[index].label == nil
        }
        let lastClause = startsClause.lastIndex(of: true) ?? 0
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            Image(systemName: phrases.first?.symbol ?? "circle.fill")
                .emphasis(.subtle)
                .frame(width: 16)
            FlowLayout(spacing: Spacing.xxs, lineSpacing: Spacing.xxs) {
                AvatarView(actor: events.first?.actor, size: 16)
                Text(events.first?.actor?.login ?? "ghost")
                    .font(typography.caption.semibold)
                    .emphasis(.primary)
                ForEach(Array(phrases.enumerated()), id: \.offset) { index, phrase in
                    if index > 0, startsClause[index] {
                        if index == lastClause {
                            Text("and").emphasis(.subtle)
                        } else {
                            // Hugs the word before it, across the layout's spacing.
                            Text(verbatim: ",").emphasis(.subtle).padding(.leading, -Spacing.xxs)
                        }
                    }
                    if startsClause[index] {
                        Text(phrase.verb).emphasis(.secondary)
                    }
                    if let label = phrase.label {
                        LabelPill(label: label)
                    }
                    if let object = phrase.object {
                        Text(object)
                            .font(typography.caption.medium)
                            .emphasis(.primary)
                    }
                }
                if let date = events.last?.date {
                    RelativeTimeText(date: date).emphasis(.subtle)
                }
            }
        }
        .font(typography.caption.font)
        .padding(.horizontal, Spacing.xxs)
    }
}
