import AppKit
import SwiftUI

/// Where clicking a review queue row opens its pull request.
enum ReviewQueueRouting {
    nonisolated enum Choice: Equatable {
        case plume
        case browser(URL)
        /// A fixture row with the Review lab off, whose URL names no real pull
        /// request, or a row whose URL doesn't parse: there is nowhere to
        /// open either.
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

    /// The row's open mark: a chevron where the row opens inside Plume, the
    /// link mark otherwise.
    nonisolated static func openSymbol(for choice: Choice) -> String {
        choice == .plume ? "chevron.forward" : LinkOpenIcon.symbol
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

    static let rowsAreFixtures: Bool = {
        #if DEBUG
        ReviewQueueFixture.isActive
        #else
        false
        #endif
    }()
}

/// What a review queue row's click and menu do, beyond opening a browser.
struct ReviewQueueRowActions {
    /// Wherever `ReviewQueueRouting` sends the pull request.
    let open: (ReviewQueue.Row) -> Void
    let openInPlume: (ReviewQueue.Row) -> Void
}

/// The review queue's groups, or the message standing in for them. The body
/// has no container of its own, so each element takes `transition` from
/// whatever stack holds it.
struct ReviewQueueList: View, ThemedView {
    let store: ReviewQueueStore
    /// Whether each group's header folds its rows. The list has no header of
    /// its own; whoever shows one decides whether that collapses.
    let isCollapsible: Bool
    var transition: (Int) -> AnyTransition = { _ in .identity }
    let actions: ReviewQueueRowActions
    @Environment(\.theme) var theme
    @State private var settings = AppSettings.shared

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
            let showsOwner = (settings.projectsConfiguration.reviewQueueOwnerPrefix ?? .auto)
                .showsOwner(amongNamesWithOwner: store.repositories.map(\.nameWithOwner))
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, entry in
                ReviewQueueGroupView(
                    group: entry.group, rows: entry.rows, isCollapsible: isCollapsible,
                    showsOwner: showsOwner, actions: actions,
                    route: { ReviewQueueRouting.choice(for: $0, root: store.root(for: $0.reference)) }
                )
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
    let showsOwner: Bool
    let actions: ReviewQueueRowActions
    let route: (ReviewQueue.PullRequest) -> ReviewQueueRouting.Choice
    @Environment(\.theme) var theme
    @AppStorage private var storedExpansion: Bool
    /// What the bracket and rows animate, rather than the stored setting:
    /// `@AppStorage` delivers its new value in a transaction of its own.
    @State private var isShown: Bool

    init(
        group: ReviewQueue.Group, rows: [ReviewQueue.Row], isCollapsible: Bool, showsOwner: Bool,
        actions: ReviewQueueRowActions, route: @escaping (ReviewQueue.PullRequest) -> ReviewQueueRouting.Choice
    ) {
        self.route = route
        self.group = group
        self.rows = rows
        self.isCollapsible = isCollapsible
        self.showsOwner = showsOwner
        self.actions = actions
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
                emphasis: .secondary,
                action: toggleAction
            )
            .font(typography.caption.font)
        } rows: {
            if isExpanded {
                ForEach(rows) { row in
                    ReviewQueueRow(
                        row: row, group: group, showsOwner: showsOwner, actions: actions,
                        openSymbol: ReviewQueueRouting.openSymbol(for: route(row.pullRequest))
                    )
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
/// column, its status right after the title, and the info pane's open mark
/// and actions menu at the trailing edge.
struct ReviewQueueRow: View, ThemedView {
    static let horizontalPadding: CGFloat = 10

    let row: ReviewQueue.Row
    let group: ReviewQueue.Group
    let showsOwner: Bool
    let actions: ReviewQueueRowActions
    let openSymbol: String
    @Environment(\.theme) var theme
    @Environment(\.openSettings) private var openSettings
    @State private var isHoveringMenu = false

    private var pull: ReviewQueue.PullRequest { row.pullRequest }
    private var summary: PullRequestSummary { PullRequestSummary(pull.entry) }
    private var label: String { pull.reference.shorthand }
    private var url: URL? { URL(string: pull.entry.url) }

    private var detail: String {
        let repository = showsOwner ? pull.nameWithOwner : String(pull.nameWithOwner.split(separator: "/").last ?? "")
        return [
            "\(repository) \(pull.reference.numberLabel)",
            group == .authored ? nil : pull.author,
            row.stacked.isEmpty ? nil : "+\(row.stacked.count) stacked",
        ].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    PullRequestGlyphImage(glyph: PullRequestRowContent.leading(summary))
                }
                .font(typography.caption.font)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(pull.entry.title)
                            .font(typography.body.font)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        HStack(spacing: 4) {
                            ForEach(PullRequestRowContent.trailing(summary), id: \.self) { glyph in
                                PullRequestGlyphImage(glyph: glyph)
                            }
                        }
                        .font(typography.caption.font)
                        .fixedSize()
                    }
                    Text(detail)
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Image(systemName: openSymbol)
                    .foregroundStyle(colors.selection)
                    .font(typography.caption.font)
                    .frame(width: InfoPaneLayout.iconColumnWidth)
                    .plumeID(AccessibilityID.homeReviewRowOpen, label: label, value: openSymbol, invoke: open)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InfoPaneRowButtonStyle(suppressesWash: isHoveringMenu))
        .contextMenu { RowMenuItems(entries: menuEntries) }
        .help(pull.entry.url)
        .plumeID(
            AccessibilityID.homeReviewRow,
            label: label,
            value: row.stacked.isEmpty ? group.rawValue : "\(group.rawValue), stack of \(row.stackSize)",
            invoke: open
        )
        .overlay(alignment: .bottomTrailing) { actionsMenu }
    }

    private func open() { actions.open(row) }

    private var actionsMenu: some View {
        Menu { RowMenuItems(entries: menuEntries) } label: {
            RowMenuLabel(isHovering: isHoveringMenu)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(Emphasis.subtle.textHierarchy)
        .plumeHover { isHoveringMenu = $0 }
        .padding(-OverlaidControlWash.inset)
        .padding(.bottom, InfoPaneLayout.rowVerticalPadding)
        .help("Pull Request Actions")
        .plumeID(AccessibilityID.homeReviewRowMenu, label: label)
        .background { RowMenuItemRegistrations(entries: menuEntries, label: label) }
    }

    /// A fixture's URL names no real pull request, so it has no browser item.
    private var menuEntries: [RowMenu.Entry] {
        let labEnabled = AppSettings.shared.labsReviewEnabled
        let opensInBrowser = url != nil && !ReviewQueueRouting.rowsAreFixtures
        var entries: [RowMenu.Entry] = []
        if labEnabled {
            entries.append(.action("Open in Plume", AccessibilityID.homeReviewRowOpenInPlume, isEnabled: true) {
                actions.openInPlume(row)
            })
        }
        entries.append(.action("Open on GitHub", AccessibilityID.homeReviewRowOpenOnGitHub, isEnabled: opensInBrowser, perform: openOnGitHub))
        entries.append(.action("Copy URL", AccessibilityID.homeReviewRowCopyURL, isEnabled: url != nil, perform: copyURL))
        if labEnabled {
            entries.append(.action("Always Open PRs In…", AccessibilityID.homeReviewRowAlwaysOpenIn, isEnabled: true, perform: openProjectsSettings))
        }
        return entries
    }

    private func openOnGitHub() {
        guard let url, !ReviewQueueRouting.rowsAreFixtures else { return }
        NSWorkspace.shared.open(url)
    }

    private func copyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pull.entry.url, forType: .string)
    }

    private func openProjectsSettings() {
        UserDefaults.standard.set(SettingsPane.projects.rawValue, forKey: SettingsPane.selectionKey)
        openSettings()
    }
}
