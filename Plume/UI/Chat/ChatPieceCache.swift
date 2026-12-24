import Foundation
import Observation

/// Memoizes a chat list's pieces across rebuilds, message by message.
///
/// `TranscriptStore` replaces the whole message array on every file change,
/// and a streamed reply rebuilds every 100 ms, so a rebuild that re-split
/// every message would cost the transcript's whole length each time. Instead
/// each message keeps its finished pieces, and a rebuild re-splits only the
/// messages whose `ChatPieceSplitter.MessageSplitKey` changed, or whose chip
/// titles did. Typically that is the last one or two. Titles are checked
/// again only at a new `referenceRevision`, so the caller must pass one that
/// moves whenever a title it may show changes, even while it was unmounted;
/// `ReferenceChipStore.revision(for:)` does. Each message also keeps
/// the parse of every markdown source it drew, so a change that re-splits
/// them all (a new width, say) parses nothing again. Everything is pruned to
/// the messages the current build holds, so the cache is exactly as large as
/// the transcript on screen.
///
/// A tab's cache outlives its view (`forTab`), because switching tasks
/// unmounts the chat and remounting it would otherwise re-split the whole
/// transcript on the main thread.
///
/// Separate from `MarkdownCache`, whose 512 entries are a render cache for
/// realized rows: filling it from here would evict what the view needs.
@MainActor
final class ChatPieceCache {
    private var lastBuild: (inputs: Inputs, pieces: [ChatPiece])?
    private var builtOutline: ChatOutline?
    private var entries: [String: MessageEntry] = [:]
    private let sources = SourceTable()
    private var artifactTitles: ArtifactChipTitles?

    /// A tab's artifact titles as its last build had them, for its composer.
    /// Outlives the tab's cache, which `forTab` may drop while the composer
    /// still shows.
    @Observable
    final class TabArtifactTitles {
        @ObservationIgnored fileprivate(set) var titles = ArtifactChipTitles(messages: [])
        /// Moves after `titles` changes, on a later main-actor turn, because a
        /// build may run during a view update.
        fileprivate(set) var revision = 0

        fileprivate func update(_ titles: ArtifactChipTitles) {
            guard titles != self.titles else { return }
            self.titles = titles
            Task { revision += 1 }
        }
    }

    private var tabArtifactTitles: TabArtifactTitles?
    private static var artifactTitlesByTab: [UUID: TabArtifactTitles] = [:]

    static func artifactTitles(forTab tabID: UUID) -> TabArtifactTitles {
        if let titles = artifactTitlesByTab[tabID] { return titles }
        let titles = TabArtifactTitles()
        artifactTitlesByTab[tabID] = titles
        return titles
    }
    /// Each piece's outline weight, with the content it was computed from.
    private var outlineWeights: [String: (content: ChatPiece.Content, weight: CGFloat)] = [:]

    private struct Inputs: Equatable {
        let messages: [ChatMessage]
        let status: TaskStatus
        let hiddenToolUseIDs: Set<String>
        let expandedAgentMessages: Set<String>
        let expandedUserMessages: Set<String>
        let turns: ChatTurnCollapse.Plan
        let dimensions: Dimensions
        let referenceRevision: Int
        let linkBase: URL?
        let teamKeys: Set<String>
    }

    /// One markdown source a message drew, parsed, with its chips written in.
    private struct Source {
        let blocks: [MarkdownBlock.Parsed]
        /// Each link's target, in order, nil where a link isn't one. Nil
        /// until scanned, and never scanned for a source with no link.
        var targets: [ReferenceTarget?]?
        /// The chip title each target resolved to when `chipped` was written.
        var titles: [String?]?
        var chipped: [MarkdownBlock.Parsed]?

        var output: [MarkdownBlock.Parsed] { chipped ?? blocks }
    }

    /// Every source the kept messages drew, so a message drawing text an
    /// earlier one drew parses nothing. Counted per message, and pruned when
    /// no kept message draws it.
    private final class SourceTable {
        var sources: [String: Source] = [:]
        var references: [String: Int] = [:]

        func retain(_ entry: MessageEntry) {
            for markdown in entry.sources.keys { references[markdown, default: 0] += 1 }
        }

        func release(_ entry: MessageEntry) {
            for markdown in entry.sources.keys {
                let count = (references[markdown] ?? 1) - 1
                if count > 0 {
                    references[markdown] = count
                } else {
                    references[markdown] = nil
                    sources[markdown] = nil
                }
            }
        }
    }

    private struct MessageEntry {
        let key: ChatPieceSplitter.MessageSplitKey
        let split: ChatPieceSplitter.MessageSplit
        let sources: [String: Source]
        let targets: [ReferenceTarget]
    }

    var lastBuiltPieces: [ChatPiece] { lastBuild?.pieces ?? [] }

    let turnPlans = ChatTurnCollapse.PlanCache()

    /// Every chip-shaped target the last build's links named.
    private(set) var referenceTargets: Set<ReferenceTarget> = []

    /// How many sources have actually been parsed since this cache was made.
    private(set) var parseCount = 0

    /// How many messages have been split rather than reused since this cache
    /// was made.
    private(set) var splitCount = 0

    private static var byTab: [UUID: ChatPieceCache] = [:]
    /// Most recently used last. Bounds how many transcripts' parses stay in
    /// memory for tabs nobody is looking at.
    private static var recentTabs: [UUID] = []
    private static let retainedTabCount = 8

    static func forTab(_ tabID: UUID) -> ChatPieceCache {
        recentTabs.removeAll { $0 == tabID }
        recentTabs.append(tabID)
        if recentTabs.count > retainedTabCount {
            byTab.removeValue(forKey: recentTabs.removeFirst())
        }
        if let cache = byTab[tabID] { return cache }
        let cache = ChatPieceCache()
        cache.tabArtifactTitles = artifactTitles(forTab: tabID)
        byTab[tabID] = cache
        return cache
    }

    /// The minimap's outline of the last build's pieces, made once per build.
    var outline: ChatOutline {
        if let builtOutline { return builtOutline }
        let pieces = lastBuild?.pieces ?? []
        var weights: [String: (content: ChatPiece.Content, weight: CGFloat)] = [:]
        weights.reserveCapacity(pieces.count)
        let outline = ChatOutlineBuilder.outline(from: pieces) { piece in
            if let known = outlineWeights[piece.id], known.content == piece.content {
                weights[piece.id] = known
                return known.weight
            }
            let weight = ChatOutlineBuilder.weight(of: piece)
            weights[piece.id] = (piece.content, weight)
            return weight
        }
        outlineWeights = weights
        builtOutline = outline
        return outline
    }

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
        artifactTitlesByTab.removeValue(forKey: tabID)
        recentTabs.removeAll { $0 == tabID }
    }

    func pieces(
        for messages: [ChatMessage],
        status: TaskStatus,
        hiddenToolUseIDs: Set<String>,
        expandedAgentMessages: Set<String> = [],
        expandedUserMessages: Set<String> = [],
        turns: ChatTurnCollapse.Plan = .empty,
        dimensions: Dimensions,
        referenceRevision: Int = 0,
        linkBase: URL? = nil,
        teamKeys: Set<String> = [],
        referenceTitle: @escaping (ReferenceTarget) -> String? = { _ in nil },
        linearIssueURL: @escaping (String) -> URL? = { _ in nil }
    ) -> [ChatPiece] {
        let inputs = Inputs(
            messages: messages,
            status: status,
            hiddenToolUseIDs: hiddenToolUseIDs,
            expandedAgentMessages: expandedAgentMessages,
            expandedUserMessages: expandedUserMessages,
            turns: turns,
            dimensions: dimensions,
            referenceRevision: referenceRevision,
            linkBase: linkBase,
            teamKeys: teamKeys
        )
        if let lastBuild, lastBuild.inputs == inputs {
            #if DEBUG
            SwitchLatencyProbe.note("pieceCacheHit")
            #endif
            return lastBuild.pieces
        }
        #if DEBUG
        SwitchLatencyProbe.note("pieceCacheMiss")
        #endif
        let artifactTitles = ArtifactChipTitles(messages: messages)
        let build = Build(
            previous: entries,
            sources: sources,
            linkBase: linkBase,
            teamKeys: teamKeys,
            targetsReusable: lastBuild.map { $0.inputs.linkBase == linkBase && $0.inputs.teamKeys == teamKeys } ?? true,
            titlesReusable: lastBuild?.inputs.referenceRevision == referenceRevision
                && self.artifactTitles == artifactTitles,
            artifactTitles: artifactTitles,
            referenceTitle: referenceTitle,
            linearIssueURL: linearIssueURL
        )
        let pieces = ChatPieceSplitter.pieces(
            for: messages,
            status: status,
            hiddenToolUseIDs: hiddenToolUseIDs,
            expandedAgentMessages: expandedAgentMessages,
            expandedUserMessages: expandedUserMessages,
            turns: turns,
            dimensions: dimensions,
            parse: build.parse,
            memo: build
        )
        build.releaseDropped()
        entries = build.entries
        tabArtifactTitles?.update(artifactTitles)
        self.artifactTitles = artifactTitles
        parseCount += build.parseCount
        splitCount += build.splitCount
        referenceTargets = build.foundTargets
        lastBuild = (inputs, pieces)
        builtOutline = nil
        return pieces
    }

    /// One rebuild's state: the memo the splitter asks, and the parse it
    /// calls while splitting a message the memo declined.
    private final class Build: ChatPieceSplitMemo {
        private let previous: [String: MessageEntry]
        private let sources: SourceTable
        private let linkBase: URL?
        private let teamKeys: Set<String>
        /// False when the link base changed, which reclassifies every link.
        private let targetsReusable: Bool
        /// False when a reference title or an artifact's title may have
        /// changed, so each reused message's titles are looked up again.
        private let titlesReusable: Bool
        private let artifactTitles: ArtifactChipTitles
        private let referenceTitle: (ReferenceTarget) -> String?
        private let linearIssueURL: (String) -> URL?

        private(set) var entries: [String: MessageEntry] = [:]
        private(set) var foundTargets = Set<ReferenceTarget>()
        private(set) var parseCount = 0
        private(set) var splitCount = 0
        private var splitting: [String: Source] = [:]
        private var reusedIDs = Set<String>()
        private var storedIDs = Set<String>()

        init(
            previous: [String: MessageEntry],
            sources: SourceTable,
            linkBase: URL?,
            teamKeys: Set<String>,
            targetsReusable: Bool,
            titlesReusable: Bool,
            artifactTitles: ArtifactChipTitles,
            referenceTitle: @escaping (ReferenceTarget) -> String?,
            linearIssueURL: @escaping (String) -> URL?
        ) {
            self.previous = previous
            self.sources = sources
            self.linkBase = linkBase
            self.teamKeys = teamKeys
            self.targetsReusable = targetsReusable
            self.titlesReusable = titlesReusable
            self.artifactTitles = artifactTitles
            self.referenceTitle = referenceTitle
            self.linearIssueURL = linearIssueURL
            entries.reserveCapacity(previous.count + 1)
            if !targetsReusable {
                sources.sources = sources.sources.mapValues { Source(blocks: $0.blocks) }
            }
        }

        func split(for key: ChatPieceSplitter.MessageSplitKey) -> ChatPieceSplitter.MessageSplit? {
            let id = key.message.id
            splitting = [:]
            guard targetsReusable,
                  let entry = previous[id],
                  entry.key == key,
                  titlesReusable || entry.sources.values.allSatisfy(titlesUnchanged)
            else { return nil }
            replace(id, with: entry)
            reusedIDs.insert(id)
            foundTargets.formUnion(entry.targets)
            return entry.split
        }

        func store(_ split: ChatPieceSplitter.MessageSplit, for key: ChatPieceSplitter.MessageSplitKey) {
            splitCount += 1
            let id = key.message.id
            let entry = MessageEntry(
                key: key,
                split: split,
                sources: splitting,
                targets: splitting.values.flatMap { $0.targets?.compactMap { $0 } ?? [] }
            )
            // Before the replace: a repeated id's entry may draw the same
            // source, which releasing first would prune.
            sources.retain(entry)
            replace(id, with: entry)
            reusedIDs.remove(id)
            storedIDs.insert(id)
        }

        /// Only a transcript repeating a message id replaces an entry this
        /// build already made.
        private func replace(_ id: String, with entry: MessageEntry) {
            if storedIDs.contains(id), let made = entries[id] {
                sources.release(made)
                storedIDs.remove(id)
            }
            entries[id] = entry
        }

        /// Releases the sources of every previous message this build didn't
        /// reuse. Call once, after the splitter.
        func releaseDropped() {
            guard reusedIDs.count < previous.count else { return }
            for (id, entry) in previous where !reusedIDs.contains(id) {
                sources.release(entry)
            }
        }

        private func titlesUnchanged(_ source: Source) -> Bool {
            guard let targets = source.targets else { return true }
            return source.titles == targets.map { $0.flatMap(chipTitle) }
        }

        private func chipTitle(_ target: ReferenceTarget) -> String? {
            if case .artifact(let id) = target { return artifactTitles.title(forArtifact: id) ?? "" }
            return referenceTitle(target)
        }

        /// A cheap check for the early-exit guard: the actual identifier
        /// shape, not a bare hyphen, so an ordinary bullet or dash doesn't
        /// defeat the fast path.
        private func mayContainBareLinearMention(_ markdown: String) -> Bool {
            let ns = markdown as NSString
            return ConversationReferenceScanner.identifierPattern.firstMatch(
                in: markdown, range: NSRange(location: 0, length: ns.length)
            ) != nil
        }

        func parse(_ markdown: String) -> [MarkdownBlock.Parsed] {
            if let source = splitting[markdown] { return source.output }
            var source: Source
            if let shared = sources.sources[markdown] {
                source = shared
            } else {
                parseCount += 1
                source = Source(blocks: MarkdownBlock.parseWithSources(markdown))
            }
            defer {
                splitting[markdown] = source
                sources.sources[markdown] = source
            }
            guard markdown.contains("](") || markdown.contains("://") || mayContainBareLinearMention(markdown) else {
                return source.output
            }

            let targets = source.targets ?? ChatPieceCache.targets(in: source.blocks, base: linkBase, teamKeys: teamKeys)
            source.targets = targets
            foundTargets.formUnion(targets.compactMap { $0 })
            let titles = targets.map { $0.flatMap(chipTitle) }
            if source.titles != titles {
                source.titles = titles
                source.chipped = titles.contains(where: { $0 != nil }) ? chipped(source.blocks) : nil
            }
            return source.output
        }

        private func chipped(_ blocks: [MarkdownBlock.Parsed]) -> [MarkdownBlock.Parsed] {
            blocks.map { entry in
                MarkdownBlock.Parsed(
                    block: entry.block.mappingInline { text in
                        ReferenceChipText.rewrite(
                            text,
                            title: { destination, label in
                                let target = ReferenceChipText.url(forDestination: destination)
                                    .flatMap { ReferenceTarget.classify($0, base: linkBase) }
                                if case .artifact(let id) = target {
                                    return artifactTitles.title(forArtifact: id, label: label, destination: destination)
                                }
                                return target.flatMap(chipTitle)
                            },
                            linearMention: { identifier in
                                guard teamKeys.contains(LinearIdentifier.teamKey(of: identifier)),
                                      let title = chipTitle(.linear(identifier: identifier)),
                                      let url = linearIssueURL(identifier) else { return nil }
                                return (title, url)
                            }
                        )
                    },
                    source: entry.source
                )
            }
        }
    }

    /// Scanned per block, so a fence's backtick can't pair with an inline
    /// one after it and hide the links between them as code.
    private static func targets(in blocks: [MarkdownBlock.Parsed], base: URL?, teamKeys: Set<String>) -> [ReferenceTarget?] {
        blocks.flatMap { entry -> [ReferenceTarget?] in
            if case .codeBlock = entry.block { return [] }
            let ns = entry.source as NSString
            let labeled = MarkdownHighlighter.linkRanges(in: entry.source).filter { !$0.isImage }.map { link in
                ReferenceChipText.url(forDestination: ns.substring(with: link.destination))
                    .flatMap { ReferenceTarget.classify($0, base: base) }
            }
            let bare = MarkdownHighlighter.bareLinkRanges(in: entry.source).map { link in
                ReferenceChipText.url(forDestination: ns.substring(with: link.url))
                    .flatMap { ReferenceTarget.classify($0, base: base) }
            }
            let mentions = MarkdownHighlighter.bareLinearMentionRanges(in: entry.source)
                .filter { teamKeys.contains(LinearIdentifier.teamKey(of: $0.identifier)) }
                .map { ReferenceTarget.linear(identifier: $0.identifier) as ReferenceTarget? }
            return labeled + bare + mentions
        }
    }
}
