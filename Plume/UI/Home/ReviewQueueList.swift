import AppKit
import SwiftUI

/// Where clicking a review queue row opens its pull request.
enum ReviewQueueRouting {
    nonisolated enum Choice: Equatable {
        case plume
        case browser(URL)
        /// A fixture row with the Review lab off: its URL names no real pull
        /// request, so there is nowhere to open it.
        case nowhere
    }

    nonisolated static func choice(
        for url: URL,
        rowsAreFixtures: Bool,
        labEnabled: Bool,
        destination: PullRequestDestination
    ) -> Choice {
        if rowsAreFixtures { return labEnabled ? .plume : .nowhere }
        return PullRequestRouting.shouldOpenInPlume(url: url, labEnabled: labEnabled, destination: destination)
            ? .plume
            : .browser(destination.openingURL(for: url))
    }

    static func choice(for pull: ReviewQueue.PullRequest, root: String?) -> Choice {
        guard let url = URL(string: pull.entry.url) else { return .nowhere }
        let settings = AppSettings.shared
        let labEnabled = settings.labsReviewEnabled
        return choice(
            for: url,
            rowsAreFixtures: rowsAreFixtures,
            labEnabled: labEnabled,
            destination: settings.projectsConfiguration.resolvedPullRequestDestination(forRoot: root, labEnabled: labEnabled)
        )
    }

    private static var rowsAreFixtures: Bool {
        #if DEBUG
        ReviewQueueFixture.isActive
        #else
        false
        #endif
    }
}

/// The review queue's groups, or the message standing in for them. The body
/// has no container of its own, so each element takes `transition` from
/// whatever stack holds it.
struct ReviewQueueList: View, ThemedView {
    let store: ReviewQueueStore
    let isCollapsible: Bool
    var transition: (Int) -> AnyTransition = { _ in .identity }
    let open: (ReviewQueue.Row) -> Void
    @Environment(\.theme) var theme

    private struct GroupRows: Identifiable {
        let group: ReviewQueue.Group
        let rows: [ReviewQueue.Row]
        var id: ReviewQueue.Group { group }
    }

    private static func groups(of queue: ReviewQueue) -> [GroupRows] {
        ReviewQueue.Group.allCases
            .map { GroupRows(group: $0, rows: queue.rows(in: $0)) }
            .filter { !$0.rows.isEmpty }
    }

    /// How many elements `transition` is asked about.
    static func elementCount(of store: ReviewQueueStore) -> Int {
        guard let queue = store.queue, !queue.isEmpty else { return 1 }
        return groups(of: queue).count + (store.failureMessage == nil ? 0 : 1)
    }

    static func rowCount(of store: ReviewQueueStore) -> Int {
        guard let queue = store.queue else { return 0 }
        return ReviewQueue.Group.allCases.reduce(0) { $0 + queue.rows(in: $1).count }
    }

    static func stateValue(of store: ReviewQueueStore) -> String {
        if let queue = store.queue {
            let counts = ReviewQueue.Group.allCases.map { "\($0.rawValue): \(queue.rows(in: $0).count)" }.joined(separator: ", ")
            return counts + (store.isPartial ? ", partial" : "") + (store.isStale ? ", failed" : "")
        }
        return store.failureMessage == nil ? "loading" : "failed"
    }

    var body: some View {
        if let queue = store.queue, !queue.isEmpty {
            let groups = Self.groups(of: queue)
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, entry in
                ReviewQueueGroupView(group: entry.group, rows: entry.rows, isCollapsible: isCollapsible, open: open)
                    .transition(transition(index))
            }
            if let failure = store.failureMessage {
                message(
                    store.isStale ? "Couldn't refresh reviews: \(failure)" : "Some reviews couldn't load: \(failure)",
                    id: AccessibilityID.homeReviewsError
                )
                .padding(.top, 8)
                .transition(transition(groups.count))
            }
        } else if store.queue != nil, store.failureMessage == nil {
            message("Nothing to review.", id: AccessibilityID.homeReviewsEmptyState)
                .transition(transition(0))
        } else if let failure = store.failureMessage {
            message("Couldn't load reviews: \(failure)", id: AccessibilityID.homeReviewsError)
                .transition(transition(0))
        } else {
            message("Loading reviews…", id: AccessibilityID.homeReviewsLoading)
                .transition(transition(0))
        }
    }

    private func message(_ text: String, id: String) -> some View {
        ReviewQueueMessage(text: text, id: id)
    }
}

struct ReviewQueueMessage: View, ThemedView {
    let text: String
    let id: String
    @Environment(\.theme) var theme

    var body: some View {
        Text(text)
            .font(typography.body.font)
            .emphasis(.secondary)
            .lineLimit(2)
            .padding(.horizontal, ReviewQueueRow.horizontalPadding)
            .plumeID(id)
    }
}

/// One group under an info-pane-style subgroup header, whose bracket reaches
/// into the row inset beside it.
private struct ReviewQueueGroupView: View, ThemedView {
    let group: ReviewQueue.Group
    let rows: [ReviewQueue.Row]
    let isCollapsible: Bool
    let open: (ReviewQueue.Row) -> Void
    @Environment(\.theme) var theme
    @AppStorage private var storedExpansion: Bool
    /// What the bracket and rows animate, rather than the stored setting:
    /// `@AppStorage` delivers its new value in a transaction of its own.
    @State private var isShown: Bool

    init(group: ReviewQueue.Group, rows: [ReviewQueue.Row], isCollapsible: Bool, open: @escaping (ReviewQueue.Row) -> Void) {
        self.group = group
        self.rows = rows
        self.isCollapsible = isCollapsible
        self.open = open
        let storage = AppStorage(wrappedValue: true, "homeReviews.\(group.rawValue).expanded")
        _storedExpansion = storage
        _isShown = State(initialValue: storage.wrappedValue)
    }

    private var isExpanded: Bool { !isCollapsible || isShown }

    var body: some View {
        InfoPaneBracketedSection(isExpanded: isExpanded, level: .nested) {
            InfoPaneSubgroupHeader(
                title: group.title,
                count: rows.count,
                isExpanded: isExpanded,
                accessibilityID: AccessibilityID.homeReviewsGroupHeader,
                accessibilityLabel: group.rawValue,
                action: toggleAction
            )
            .font(typography.caption.font)
        } rows: {
            if isExpanded {
                ForEach(rows) { row in
                    ReviewQueueRow(row: row, group: group) { open(row) }
                }
            }
        }
        .padding(.horizontal, ReviewQueueRow.horizontalPadding)
        .environment(\.infoPaneRowWash, InfoPaneRowWash(
            inset: ReviewQueueRow.horizontalPadding, cornerRadius: SidebarMetrics.selectionCornerRadius
        ))
        .onChange(of: storedExpansion) { _, stored in
            if stored != isShown { isShown = stored }
        }
    }

    private var toggleAction: (() -> Void)? {
        guard isCollapsible else { return nil }
        return toggle
    }

    private func toggle() {
        withAnimation(InfoPaneLayout.sectionAnimation) { isShown.toggle() }
        storedExpansion = isShown
    }
}

/// A pull request on the info pane's columns: its state glyph in the icon
/// column, under its group's bracket stub.
struct ReviewQueueRow: View, ThemedView {
    static let horizontalPadding: CGFloat = 10

    let row: ReviewQueue.Row
    let group: ReviewQueue.Group
    let action: () -> Void
    @Environment(\.theme) var theme

    private var summary: PullRequestSummary { PullRequestSummary(row.pullRequest.entry) }

    private var detail: String {
        let reference = row.pullRequest.reference
        return [
            "\(reference.owner)/\(reference.repo) \(reference.numberLabel)",
            group == .authored ? nil : row.pullRequest.author,
            row.stacked.isEmpty ? nil : "+\(row.stacked.count) stacked",
        ].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    PullRequestGlyphImage(glyph: PullRequestRowContent.leading(summary))
                }
                .font(typography.caption.font)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.pullRequest.entry.title)
                        .font(typography.body.font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(detail)
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    ForEach(PullRequestRowContent.trailing(summary), id: \.self) { glyph in
                        PullRequestGlyphImage(glyph: glyph)
                    }
                }
                .font(typography.caption.font)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InfoPaneRowButtonStyle())
        .help(row.pullRequest.entry.url)
        .plumeID(
            AccessibilityID.homeReviewRow,
            label: row.pullRequest.reference.shorthand,
            value: row.stacked.isEmpty ? group.rawValue : "\(group.rawValue), stack of \(row.stackSize)",
            invoke: action
        )
    }
}
