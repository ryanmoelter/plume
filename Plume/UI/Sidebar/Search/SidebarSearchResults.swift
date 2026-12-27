import SwiftData
import SwiftUI

/// What the sidebar shows in place of its task list while the search field
/// holds a query: hits grouped by task, live tasks first, then the archive.
/// Its rows sit directly in the sidebar's `LazyVStack`.
struct SidebarSearchResults: View {
    let model: ConversationSearchModel

    var body: some View {
        if let status {
            Text(status.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, SidebarMetrics.headerLeadingPadding)
                .padding(.vertical, SidebarMetrics.rowVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .plumeID(AccessibilityID.sidebarSearchStatus, value: status.value)
                .transition(.sidebarSearchSwap)
        }
        if let results = model.results {
            ForEach(results.live) { group in
                groupRows(group, followsHeader: false)
            }
            if !results.archived.isEmpty {
                Text("Archived")
                    .sidebarSectionHeader()
                    .padding(.top, SidebarMetrics.headerTopSpacing)
                ForEach(results.archived) { group in
                    groupRows(group, followsHeader: group.id == results.archived.first?.id)
                }
            }
        }
    }

    private var status: (text: String, value: String)? {
        if let progress = model.indexing {
            return ("Indexing… \(progress.done) of \(progress.total)", "indexing \(progress.done) of \(progress.total)")
        }
        if model.showsNoResults {
            let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
            return ("No results for \u{2018}\(query)\u{2019}", "no results")
        }
        return nil
    }

    @ViewBuilder
    private func groupRows(_ group: ConversationSearchGroup, followsHeader: Bool) -> some View {
        SidebarSearchGroupHeader(group: group)
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.top, followsHeader ? 0 : SidebarMetrics.rowVerticalPadding + Spacing.xxs)
            .padding(.bottom, Spacing.xxxs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .plumeID(
                AccessibilityID.sidebarSearchGroupHeader,
                label: group.taskTitle,
                value: group.isArchived ? "archived" : "live"
            )
        ForEach(group.titleHits + group.hits) { hit in
            let row = ConversationSearchRow.hit(hit)
            let isSelected = model.selectedRowID == row.id
            SidebarSearchHitRow(hit: hit, isArchived: group.isArchived, isSelected: isSelected)
                .sidebarRow(isSelected: isSelected, washID: row.id)
                .onTapGesture { model.open(row) }
                .id(row.id)
                .plumeID(
                    AccessibilityID.sidebarSearchResultRow,
                    label: "\(group.taskTitle): \(hit.snippet.text)",
                    value: (hit.messageID ?? "title") + (isSelected ? "; selected" : ""),
                    invoke: { model.open(row) }
                )
        }
        if group.moreCount > 0 {
            let row = ConversationSearchRow.more(group.taskID)
            let isSelected = model.selectedRowID == row.id
            Text(group.moreCount == 1 ? "1 more match" : "\(group.moreCount) more matches")
                .font(.callout)
                .foregroundStyle(.secondary)
                .sidebarRow(isSelected: isSelected, washID: row.id)
                .onTapGesture { model.open(row) }
                .id(row.id)
                .plumeID(
                    AccessibilityID.sidebarSearchMoreRow,
                    label: group.taskTitle,
                    value: "\(group.moreCount)" + (isSelected ? "; selected" : ""),
                    invoke: { model.open(row) }
                )
        }
    }
}

extension AnyTransition {
    /// Search results and the task list replacing each other: the outgoing
    /// rows fade out before the incoming ones fade in, so the two never
    /// overlap.
    static let sidebarSearchSwap = AnyTransition.asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.1).delay(0.08)),
        removal: .opacity.animation(.easeIn(duration: 0.08))
    )
}

/// The task's title, with the icon and status badge its sidebar row shows.
private struct SidebarSearchGroupHeader: View {
    let group: ConversationSearchGroup
    @Query private var tasks: [WorkTask]
    @Environment(\.theme) private var theme

    init(group: ConversationSearchGroup) {
        self.group = group
        let taskID = group.taskID
        _tasks = Query(filter: #Predicate<WorkTask> { $0.id == taskID })
    }

    var body: some View {
        let task = tasks.first
        let status = task.map(TaskRowView.liveStatus(of:)) ?? .notStarted
        let isInactive = task.map { TaskRowView.isInactive(status: status, tabKinds: $0.liveTabs.map(\.kind)) } ?? false
        HStack(alignment: .top, spacing: Spacing.xs) {
            SidebarIconTitle(
                icon: task.flatMap { task in
                    task.iconName.map { SidebarTaskIcon(task: task, name: $0, isInactive: isInactive) }
                },
                iconMinWidth: SidebarMetrics.taskIconMinWidth,
                spacing: Spacing.xxs
            ) {
                Text(highlighted(
                    ConversationSearchSnippet(text: group.taskTitle, match: group.taskTitleMatch),
                    style: theme.colors.findHighlight,
                    isSelected: false
                ))
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: Spacing.xxs)
            if let task {
                StatusBadge(
                    status: status,
                    workStartedAt: StatusEngine.shared.workStarted(forTask: task.id),
                    isUnread: TaskRowView.isUnread(task, status: status),
                    delegatedWorkHidesUnread: false
                )
            }
        }
    }
}

private struct SidebarSearchHitRow: View {
    let hit: ConversationSearchHit
    let isArchived: Bool
    let isSelected: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Text(snippet)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let caption {
                captionLine(caption)
            }
            if isArchived, isSelected {
                captionLine("Return to unarchive and open")
            }
        }
    }

    private func captionLine(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var caption: String? {
        let time = hit.timestamp.map { ChatTimestampFormat.string(for: $0, now: .now) }
        let parts = [hit.tabTitle, time].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var snippet: AttributedString {
        highlighted(hit.snippet, style: theme.colors.findHighlight, isSelected: isSelected)
    }
}

private func highlighted(
    _ snippet: ConversationSearchSnippet,
    style: ChatFindHighlightStyle,
    isSelected: Bool
) -> AttributedString {
    let text = snippet.text
    var attributed = AttributedString(text)
    guard let match = snippet.match else { return attributed }
    let utf16 = text.utf16
    let lower = utf16.index(utf16.startIndex, offsetBy: match.lowerBound)
    let upper = utf16.index(utf16.startIndex, offsetBy: match.upperBound)
    guard let range = Range(lower..<upper, in: attributed) else { return attributed }
    attributed[range].backgroundColor = style.color.opacity(isSelected ? 0.55 : style.tintOpacity + 0.1)
    return attributed
}
