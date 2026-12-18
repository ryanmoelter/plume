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
        if let results = model.results, !model.isQueryTooShort {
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
        if model.isQueryTooShort {
            return ("Type \(ConversationSearchDatabase.minimumQueryLength) or more characters", "too short")
        }
        if let progress = model.indexing {
            return ("Indexing… \(progress.done) of \(progress.total)", "indexing \(progress.done) of \(progress.total)")
        }
        if model.showsNoResults {
            return ("No results", "no results")
        }
        return nil
    }

    @ViewBuilder
    private func groupRows(_ group: ConversationSearchGroup, followsHeader: Bool) -> some View {
        Text(group.taskTitle)
            .font(.body.weight(.medium))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.top, followsHeader ? 0 : SidebarMetrics.rowVerticalPadding + 4)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .plumeID(
                AccessibilityID.sidebarSearchGroupHeader,
                label: group.taskTitle,
                value: group.isArchived ? "archived" : "live"
            )
        ForEach(group.hits) { hit in
            let row = ConversationSearchRow.hit(hit)
            let isSelected = model.selectedRowID == row.id
            SidebarSearchHitRow(hit: hit, isSelected: isSelected)
                .sidebarRow(isSelected: isSelected, washID: row.id)
                .onTapGesture { model.open(row) }
                .id(row.id)
                .plumeID(
                    AccessibilityID.sidebarSearchResultRow,
                    label: "\(group.taskTitle): \(hit.snippet.text)",
                    value: hit.messageID + (isSelected ? "; selected" : ""),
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

private struct SidebarSearchHitRow: View {
    let hit: ConversationSearchHit
    let isSelected: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(snippet)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var caption: String? {
        let time = hit.timestamp.map { $0.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)) }
        let parts = [hit.tabTitle, time].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var snippet: AttributedString {
        let text = hit.snippet.text
        guard let match = hit.snippet.match else { return AttributedString(text) }
        let utf16 = text.utf16
        let lower = utf16.index(utf16.startIndex, offsetBy: match.lowerBound)
        let upper = utf16.index(utf16.startIndex, offsetBy: match.upperBound)
        var attributed = AttributedString(text)
        guard let range = Range(lower..<upper, in: attributed) else { return attributed }
        let style = theme.colors.findHighlight
        attributed[range].backgroundColor = style.color.opacity(isSelected ? 0.55 : style.tintOpacity + 0.1)
        return attributed
    }
}
