import Foundation

/// What the index needs to know about a tab Plume holds, snapshotted from
/// SwiftData on the main actor.
nonisolated struct ConversationSearchTab: Equatable, Sendable {
    var tabID: UUID
    var taskID: UUID
    var taskTitle: String
    var tabTitle: String
    var isArchived: Bool
    /// Whether the task has more than one indexed tab, so a hit names its tab.
    var namesTab: Bool
    /// Whether the tab draws Plume's chat, where a result can land in the
    /// find bar. A terminal-transport tab draws the CLI's own interface.
    var showsChat: Bool
    /// False for a tab searched by its title only: a terminal,
    /// or an agent tab with no conversation yet.
    var indexesMessages = true
    var isHeadlessCodex = false
    var isHeadlessAntigravity = false
    var transcriptPath: String?
    var sessionID: String?
    var workingDirectory: String?
}

/// A hit's line of context, with the match marked.
nonisolated struct ConversationSearchSnippet: Equatable, Sendable {
    var text: String
    /// In `text`'s UTF-16 offsets.
    var match: Range<Int>?

    static let leadingContext = 24
    static let maximumLength = 160

    /// The text around the first match of `query`, on one line, with an
    /// ellipsis where it was cut.
    static func make(text: String, query: String) -> ConversationSearchSnippet {
        let flattened = text.split(whereSeparator: \.isWhitespace).joined(separator: " ") as NSString
        let found = query.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : flattened.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        guard found.location != NSNotFound else {
            return ConversationSearchSnippet(text: clipped(flattened, from: 0, prefix: ""), match: nil)
        }
        var start = max(0, found.location - leadingContext)
        if start > 0 {
            // Start on a word boundary rather than mid-word.
            let space = flattened.range(of: " ", range: NSRange(location: start, length: found.location - start))
            if space.location != NSNotFound { start = space.location + 1 }
        }
        start = flattened.rangeOfComposedCharacterSequence(at: start).location
        let prefix = start > 0 ? "…" : ""
        let snippet = clipped(flattened, from: start, prefix: prefix)
        let lower = (prefix as NSString).length + found.location - start
        let upper = min(lower + found.length, (snippet as NSString).length)
        return ConversationSearchSnippet(text: snippet, match: lower..<upper)
    }

    /// A title with its match marked, or nil when it doesn't contain `query`.
    /// Titles are short, so they are neither flattened nor clipped.
    static func title(_ text: String, query: String) -> ConversationSearchSnippet? {
        let found = (text as NSString).range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        guard !query.isEmpty, found.location != NSNotFound else { return nil }
        return ConversationSearchSnippet(text: text, match: found.location..<NSMaxRange(found))
    }

    private static func clipped(_ text: NSString, from start: Int, prefix: String) -> String {
        let available = text.length - start
        guard available > maximumLength else { return prefix + text.substring(from: start) }
        let end = text.rangeOfComposedCharacterSequence(at: start + maximumLength).location
        return prefix + text.substring(with: NSRange(location: start, length: end - start)) + "…"
    }
}

nonisolated struct ConversationSearchHit: Identifiable, Equatable, Sendable {
    var tabID: UUID
    var taskID: UUID
    /// Nil for a title match, which opens the tab with no find bar.
    var messageID: String?
    var timestamp: Date?
    /// Nil unless the task has more than one indexed tab.
    var tabTitle: String?
    var snippet: ConversationSearchSnippet

    var id: String { messageID.map { "\(tabID.uuidString)/\($0)" } ?? "title/\(tabID.uuidString)" }
}

/// One task's hits, newest first.
nonisolated struct ConversationSearchGroup: Identifiable, Equatable, Sendable {
    var taskID: UUID
    var taskTitle: String
    var isArchived: Bool
    /// Where the query falls in `taskTitle`.
    var taskTitleMatch: Range<Int>?
    /// The tabs whose title matches, or the first tab when only the task's
    /// title does. Each shows above the message hits.
    var titleHits: [ConversationSearchHit] = []
    var hits: [ConversationSearchHit]
    /// Matching messages beyond `hits`.
    var moreCount: Int

    var id: UUID { taskID }
}

nonisolated struct ConversationSearchResults: Equatable, Sendable {
    var query: String
    var live: [ConversationSearchGroup] = []
    var archived: [ConversationSearchGroup] = []
    /// The index held more matches than it returned.
    var isTruncated = false

    var isEmpty: Bool { live.isEmpty && archived.isEmpty }

    /// Every row the keyboard steps through, in display order.
    var rows: [ConversationSearchRow] {
        (live + archived).flatMap { group in
            (group.titleHits + group.hits).map(ConversationSearchRow.hit) + (group.moreCount > 0 ? [.more(group.taskID)] : [])
        }
    }

    /// Moves the task's group to the end of the live tasks, where it sits
    /// just above the archive it left, until the next search orders it.
    mutating func unarchive(_ taskID: UUID) {
        guard let index = archived.firstIndex(where: { $0.taskID == taskID }) else { return }
        var group = archived.remove(at: index)
        group.isArchived = false
        live.append(group)
    }

    func group(_ taskID: UUID) -> ConversationSearchGroup? {
        live.first { $0.taskID == taskID } ?? archived.first { $0.taskID == taskID }
    }

    /// The hit a row opens. A "more" row opens its task's newest hit, where
    /// Find Next walks the rest.
    func hit(for row: ConversationSearchRow) -> ConversationSearchHit? {
        switch row {
        case .hit(let hit): hit
        case .more(let taskID): group(taskID)?.hits.first
        }
    }
}

nonisolated enum ConversationSearchRow: Hashable, Sendable {
    case hit(ConversationSearchHit)
    case more(UUID)

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    var id: String {
        switch self {
        case .hit(let hit): hit.id
        case .more(let taskID): "more/\(taskID.uuidString)"
        }
    }
}

nonisolated enum ConversationSearchGrouping {
    static let hitsPerTask = 3

    /// Groups `hits` by task. Live tasks come first, then archived ones;
    /// within each, tasks whose title or a tab's title matches lead, in
    /// `tabs`' order, then the task with the most recent matching message.
    /// A hit from a tab no longer in `tabs` is dropped. `text` reads a shown
    /// hit's message text, for its snippet.
    static func group(
        _ hits: [ConversationSearchRawHit],
        query: String,
        tabs tabList: [ConversationSearchTab],
        text: ([Int64]) -> [Int64: String]
    ) -> ConversationSearchResults {
        let tabs = Dictionary(tabList.map { ($0.tabID, $0) }, uniquingKeysWith: { first, _ in first })
        let titles = titleHits(in: tabList, query: query)
        var byTask: [UUID: [ConversationSearchRawHit]] = [:]
        var taskOrder = titles.order
        for hit in hits.sorted(by: newestFirst) {
            guard let tab = tabs[hit.tabID], tab.indexesMessages else { continue }
            if tab.isHeadlessCodex {
                guard let threadID = tab.sessionID, hit.sourcePath == "codex/" + threadID else { continue }
            } else if tab.isHeadlessAntigravity {
                guard let sessionID = tab.sessionID, hit.sourcePath == "antigravity/" + sessionID else { continue }
            } else if hit.sourcePath?.hasPrefix("codex/") == true || hit.sourcePath?.hasPrefix("antigravity/") == true {
                continue
            }
            if byTask[tab.taskID] == nil, titles.byTask[tab.taskID] == nil { taskOrder.append(tab.taskID) }
            byTask[tab.taskID, default: []].append(hit)
        }
        let shown = taskOrder.flatMap { (byTask[$0] ?? []).prefix(hitsPerTask) }
        let texts = text(shown.map(\.rowID))
        var results = ConversationSearchResults(query: query)
        for taskID in taskOrder {
            let taskHits = byTask[taskID] ?? []
            let title = titles.byTask[taskID]
            guard let first = title?.tab ?? taskHits.first.flatMap({ tabs[$0.tabID] }) else { continue }
            let group = ConversationSearchGroup(
                taskID: taskID,
                taskTitle: first.taskTitle,
                isArchived: first.isArchived,
                taskTitleMatch: title?.taskTitleMatch,
                titleHits: title?.hits ?? [],
                hits: taskHits.prefix(hitsPerTask).map { raw in
                    let tab = tabs[raw.tabID]
                    return ConversationSearchHit(
                        tabID: raw.tabID,
                        taskID: taskID,
                        messageID: raw.messageID,
                        timestamp: raw.timestamp,
                        tabTitle: tab?.namesTab == true ? tab?.tabTitle : nil,
                        snippet: .make(text: texts[raw.rowID] ?? "", query: query)
                    )
                },
                moreCount: max(0, taskHits.count - hitsPerTask)
            )
            if group.isArchived { results.archived.append(group) } else { results.live.append(group) }
        }
        return results
    }

    private struct TitleMatch {
        var tab: ConversationSearchTab
        var taskTitleMatch: Range<Int>?
        var hits: [ConversationSearchHit]
    }

    /// Titles come from the tabs Plume holds rather than the index, so a
    /// rename is found by the next search.
    private static func titleHits(
        in tabs: [ConversationSearchTab],
        query: String
    ) -> (byTask: [UUID: TitleMatch], order: [UUID]) {
        guard query.count >= ConversationSearchDatabase.minimumQueryLength else { return ([:], []) }
        var byTask: [UUID: TitleMatch] = [:]
        var order: [UUID] = []
        var firstTab: [UUID: ConversationSearchTab] = [:]
        for tab in tabs {
            if firstTab[tab.taskID] == nil { firstTab[tab.taskID] = tab }
            let taskMatch = ConversationSearchSnippet.title(tab.taskTitle, query: query)?.match
            let tabMatch = ConversationSearchSnippet.title(tab.tabTitle, query: query)
            guard taskMatch != nil || tabMatch != nil else { continue }
            if byTask[tab.taskID] == nil {
                order.append(tab.taskID)
                byTask[tab.taskID] = TitleMatch(tab: firstTab[tab.taskID]!, taskTitleMatch: taskMatch, hits: [])
            }
            if let tabMatch {
                byTask[tab.taskID]!.hits.append(titleHit(tab, snippet: tabMatch))
            }
        }
        for (taskID, match) in byTask where match.hits.isEmpty {
            let tab = match.tab
            byTask[taskID]!.hits = [titleHit(tab, snippet: ConversationSearchSnippet(text: tab.tabTitle))]
        }
        return (byTask, order)
    }

    private static func titleHit(_ tab: ConversationSearchTab, snippet: ConversationSearchSnippet) -> ConversationSearchHit {
        ConversationSearchHit(tabID: tab.tabID, taskID: tab.taskID, messageID: nil, snippet: snippet)
    }

    private static func newestFirst(_ lhs: ConversationSearchRawHit, _ rhs: ConversationSearchRawHit) -> Bool {
        switch (lhs.timestamp, rhs.timestamp) {
        case let (l?, r?): l != r ? l > r : lhs.rowID > rhs.rowID
        case (nil, nil): lhs.rowID > rhs.rowID
        case (nil, _): false
        case (_, nil): true
        }
    }
}
