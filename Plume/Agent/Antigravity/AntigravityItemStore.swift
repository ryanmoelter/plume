import CryptoKit
import Foundation
import Observation

/// Live and replayed Antigravity ACP conversation items per tab, mapped to
/// Plume's provider-neutral `Transcript` model.
@MainActor
@Observable
final class AntigravityItemStore {
    static let shared = AntigravityItemStore(cache: .shared)

    nonisolated struct ToolCallSnapshot: Codable, Sendable, Equatable {
        let id: String
        var title: String?
        var rawToolName: String?
        var kind: String?
        var status: String?
        var content: [JSONValue]
        var diffs: [JSONValue]
        var locations: [JSONValue]
        var rawInput: JSONValue?
        var rawOutput: JSONValue?
        var workflowRunID: String?
        var planMarkdown: String?
        var planFilePath: String?
    }

    nonisolated struct PlanEntry: Codable, Sendable, Equatable {
        let content: String
        let status: String
        let priority: String?
    }

    nonisolated enum UserBlock: Codable, Sendable, Equatable {
        case markdown(String)
        case image(ChatImage)
    }

    nonisolated enum EntryKind: Codable, Sendable, Equatable {
        case user(blocks: [UserBlock])
        case assistantText(text: String, images: [ChatImage])
        case thought(text: String)
        case toolCall(ToolCallSnapshot)
        case plan(entries: [PlanEntry])
    }

    nonisolated struct Entry: Codable, Sendable, Equatable {
        let id: String
        var kind: EntryKind
        var isLive: Bool
        /// Set on a message the user wrote until a turn answers it.
        /// Antigravity may not have saved it.
        var unanswered: Unanswered? = nil
        /// A user message's text as Antigravity got it, when the chat shows
        /// something else.
        var sentText: String? = nil

        func normalizedForCache() -> Entry {
            var entry = self
            entry.isLive = false
            return entry
        }

        /// Content-stable identifier used by unread persistence so replaying
        /// the same final entry with a different sequence number (for example
        /// when `session/load` omits thoughts or plans) preserves the unread
        /// mark across relaunches.
        var unreadToken: String {
            switch kind {
            case .toolCall(let snapshot):
                return "tool:\(snapshot.id)"
            case .assistantText(let text, let images):
                var hasher = SHA256()
                Self.feed("assistant", into: &hasher)
                Self.feed(Self.normalizedTokenText(text), into: &hasher)
                for image in images {
                    Self.feed("image", into: &hasher)
                    Self.feed(image.mediaType, into: &hasher)
                }
                return "assistant:\(Self.hexDigest(hasher.finalize()))"
            case .user(let blocks):
                var hasher = SHA256()
                Self.feed("user", into: &hasher)
                for block in blocks {
                    switch block {
                    case .markdown(let text):
                        Self.feed("markdown", into: &hasher)
                        Self.feed(Self.normalizedTokenText(text), into: &hasher)
                    case .image(let image):
                        Self.feed("image", into: &hasher)
                        Self.feed(image.mediaType, into: &hasher)
                    }
                }
                return "user:\(Self.hexDigest(hasher.finalize()))"
            case .thought(let text):
                var hasher = SHA256()
                Self.feed("thought", into: &hasher)
                Self.feed(Self.normalizedTokenText(text), into: &hasher)
                return "thought:\(Self.hexDigest(hasher.finalize()))"
            case .plan(let entries):
                var hasher = SHA256()
                Self.feed("plan", into: &hasher)
                for item in entries {
                    Self.feed(Self.normalizedTokenText(item.content), into: &hasher)
                    Self.feed(item.status, into: &hasher)
                    Self.feed(item.priority ?? "", into: &hasher)
                }
                return "plan:\(Self.hexDigest(hasher.finalize()))"
            }
        }

        private static func normalizedTokenText(_ text: String) -> String {
            text.replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func feed(_ string: String, into hasher: inout SHA256) {
            let bytes = Array(string.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }

        private static func hexDigest(_ digest: SHA256.Digest) -> String {
            digest.map { String(format: "%02x", $0) }.joined()
        }

        /// What the user wrote here, if nothing answered it. An image the
        /// history cache had no room for is left out.
        var unansweredBlocks: [UserContentBlock]? {
            guard let unanswered, case .user(let blocks) = kind else { return nil }
            let shown = blocks.compactMap { block -> UserContentBlock? in
                switch block {
                case .markdown(let text): .text(text)
                case .image(let image): image.isNotSaved ? nil : .image(image)
                }
            }
            guard let text = unanswered.text else { return shown }
            return (text.isEmpty ? [] : [.text(text)]) + shown.images.map { .image($0) }
        }

        /// Whether the entry shows anything `unansweredBlocks` lacks.
        var holdsMoreThanUnanswered: Bool {
            guard let unanswered, case .user(let blocks) = kind else { return true }
            return unanswered.text != nil || blocks.contains { block in
                if case .image(let image) = block { image.isNotSaved } else { false }
            }
        }

        /// Without its image data, for a snapshot with no room for it. Nil
        /// when it has none.
        var withoutImageData: Entry? {
            func emptied(_ image: ChatImage) -> ChatImage { ChatImage(mediaType: image.mediaType, base64: "") }
            var entry = self
            switch kind {
            case .user(let blocks):
                entry.kind = .user(blocks: blocks.map { block in
                    if case .image(let image) = block { .image(emptied(image)) } else { block }
                })
            case .assistantText(let text, let images):
                entry.kind = .assistantText(text: text, images: images.map(emptied))
            case .thought, .toolCall, .plan:
                return nil
            }
            return entry.kind == kind ? nil : entry
        }
    }

    /// A message no turn has answered.
    nonisolated struct Unanswered: Codable, Sendable, Equatable {
        /// The user's own text, when the message shows notes from other
        /// sessions around it. Nil when the user wrote everything shown.
        var text: String?
    }

    fileprivate nonisolated struct TabState: Sendable {
        var order: [String] = []
        var entries: [String: Entry] = [:]
        var nextSequence = 0
        var activeAssistantID: String?
        var activeThoughtID: String?
        var activeUserID: String?
        var activePlanID: String?
        var planFilePath: String?

        var orderedEntries: [Entry] { order.compactMap { entries[$0] } }

        func hasOutput(after index: Int) -> Bool {
            order[(index + 1)...].contains { id in
                if case .user? = entries[id]?.kind { false } else { true }
            }
        }

        mutating func nextID(prefix: String) -> String {
            nextSequence += 1
            return "\(prefix)-\(nextSequence)"
        }

        mutating func closeActiveStreaming(
            keepAssistant: Bool = false,
            keepThought: Bool = false,
            keepUser: Bool = false,
            keepPlan: Bool = true
        ) -> [String] {
            var closed: [String] = []
            if !keepAssistant, let id = activeAssistantID {
                if entries[id]?.isLive == true {
                    entries[id]?.isLive = false
                    closed.append(id)
                }
                activeAssistantID = nil
            }
            if !keepThought, let id = activeThoughtID {
                if entries[id]?.isLive == true {
                    entries[id]?.isLive = false
                    closed.append(id)
                }
                activeThoughtID = nil
            }
            if !keepUser, let id = activeUserID {
                if entries[id]?.isLive == true {
                    entries[id]?.isLive = false
                    closed.append(id)
                }
                activeUserID = nil
            }
            if !keepPlan, let id = activePlanID {
                if entries[id]?.isLive == true {
                    entries[id]?.isLive = false
                    closed.append(id)
                }
                activePlanID = nil
            }
            return closed
        }
    }

    @Observable
    fileprivate final class Tab {
        var state: TabState?
        var revision: Int = 0
        var isSavedCopy = false
        var isRestoring = false
        var hasCompletedRestore = false
        @ObservationIgnored var rendered: Transcript?
        @ObservationIgnored var positions: [String: Int] = [:]
        @ObservationIgnored var changed: Set<String> = []

        func invalidateCache() {
            rendered = nil
            positions.removeAll(keepingCapacity: true)
            changed.removeAll(keepingCapacity: true)
        }
    }

    private enum CacheOp {
        case schedule(@Sendable () -> AntigravityHistoryCache.Snapshot)
        case remove
    }

    // Per-tab observable storage: mutations to one tab never invalidate
    // observers of another tab.
    @ObservationIgnored private var tabs: [UUID: Tab] = [:]
    /// Observed only by conversation search while active, never by per-tab
    /// transcript views, preserving per-tab observation isolation.
    private(set) var contentRevisions: [UUID: UInt64] = [:]
    @ObservationIgnored private var replayStaging: [UUID: TabState] = [:]
    @ObservationIgnored private let cache: AntigravityHistoryCache?
    @ObservationIgnored private var sessionIDs: [UUID: String] = [:]
    @ObservationIgnored private var bindings: [UUID: UUID] = [:]
    @ObservationIgnored private var tabsNotSaving: Set<UUID> = []
    @ObservationIgnored private var hydratedTabs: Set<UUID> = []
    @ObservationIgnored private var activeRestores: [UUID: (binding: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var pendingCacheOps: [UUID: CacheOp] = [:]
    @ObservationIgnored private var cacheWriteTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var onLatestItemChanged: ((UUID, String?) -> Void)?
    @ObservationIgnored private var reportedLatestItems: [UUID: (entryID: String?, token: String?)] = [:]

    init(cache: AntigravityHistoryCache? = nil) {
        self.cache = cache
    }

    private func tab(for tabID: UUID) -> Tab {
        if let existing = tabs[tabID] { return existing }
        let created = Tab()
        tabs[tabID] = created
        return created
    }

    func bind(tabID: UUID, sessionID: String) {
        bind(tabID: tabID, sessionID: sessionID, schedulesSave: true)
    }

    private func bind(tabID: UUID, sessionID: String, schedulesSave: Bool) {
        guard !sessionID.isEmpty else { return }
        tabsNotSaving.remove(tabID)
        if sessionIDs[tabID] == sessionID {
            if schedulesSave, tabs[tabID]?.state != nil {
                persist(tabID: tabID)
            }
            return
        }
        let hadPreviousSession = sessionIDs[tabID] != nil
        if hadPreviousSession {
            hydratedTabs.remove(tabID)
            activeRestores.removeValue(forKey: tabID)
            reportedLatestItems.removeValue(forKey: tabID)
            if let tab = tabs[tabID] {
                tab.invalidateCache()
                tab.state = nil
                tab.isSavedCopy = false
                tab.isRestoring = false
                tab.hasCompletedRestore = false
                tab.revision += 1
            }
        }
        sessionIDs[tabID] = sessionID
        bindings[tabID] = UUID()
        if hadPreviousSession || tabs[tabID]?.state != nil {
            bumpContentRevision(forTab: tabID)
        }
        if schedulesSave, tabs[tabID]?.state != nil {
            persist(tabID: tabID)
        }
    }

    func isSavedCopy(forTab tabID: UUID) -> Bool {
        tab(for: tabID).isSavedCopy
    }

    /// Whether the history cache finished loading with nothing saved and no
    /// item has arrived since, so only a live ACP session could supply history.
    func restoreFoundNoHistory(forTab tabID: UUID) -> Bool {
        let tab = tab(for: tabID)
        return tab.hasCompletedRestore && tab.state == nil
    }

    /// Whether a history cache load for the tab is currently in flight.
    func isRestoring(forTab tabID: UUID) -> Bool {
        tab(for: tabID).isRestoring
    }

    func restore(tabID: UUID, sessionID: String) async {
        guard !sessionID.isEmpty else { return }
        bind(tabID: tabID, sessionID: sessionID, schedulesSave: false)
        guard let cache, !hydratedTabs.contains(tabID), let binding = bindings[tabID] else {
            persist(tabID: tabID)
            return
        }
        if let existing = activeRestores[tabID], existing.binding == binding {
            await existing.task.value
            return
        }
        let tab = tab(for: tabID)
        if tab.hasCompletedRestore && tab.state != nil {
            return
        }
        tab.isRestoring = true
        let writeTask = cacheWriteTasks[tabID]
        let restoreTask = Task { @MainActor [weak self] in
            await writeTask?.value
            let snapshot = await cache.load(tabID: tabID, sessionID: sessionID)
            guard let self else { return }
            if self.activeRestores[tabID]?.binding == binding {
                self.activeRestores.removeValue(forKey: tabID)
            }
            guard self.bindings[tabID] == binding else { return }
            let currentTab = self.tab(for: tabID)
            currentTab.isRestoring = false
            guard !self.hydratedTabs.contains(tabID) else { return }
            currentTab.hasCompletedRestore = true
            guard let snapshot else { return }
            let hadLiveState = self.tabs[tabID]?.state != nil
            self.restoreSnapshot(tabID: tabID, snapshot: snapshot, persistAfter: hadLiveState)
        }
        activeRestores[tabID] = (binding: binding, task: restoreTask)
        await restoreTask.value
    }

    /// Restores a cached snapshot into the tab. Cached entries are placed first
    /// in `snapshot.order`, followed by any pre-restore live entries. Colliding
    /// generated sequence IDs on pre-restore live entries are remapped above
    /// the merged sequence high-water mark so no cached entry is dropped or
    /// reordered, while server-owned IDs (such as tool calls) let live win.
    func restoreSnapshot(tabID: UUID, snapshot: AntigravityHistoryCache.Snapshot) {
        restoreSnapshot(tabID: tabID, snapshot: snapshot, persistAfter: true)
    }

    private func restoreSnapshot(
        tabID: UUID,
        snapshot: AntigravityHistoryCache.Snapshot,
        persistAfter: Bool
    ) {
        guard !hydratedTabs.contains(tabID) else { return }
        let existing = tabs[tabID]?.state ?? TabState()

        var merged = TabState()
        merged.planFilePath = existing.planFilePath ?? snapshot.planFilePath

        var maxSequence = existing.nextSequence
        for id in snapshot.order {
            if let sequence = Self.sequenceNumber(in: id) {
                maxSequence = max(maxSequence, sequence)
            }
        }
        for id in existing.order {
            if let sequence = Self.sequenceNumber(in: id) {
                maxSequence = max(maxSequence, sequence)
            }
        }
        maxSequence = max(maxSequence, snapshot.order.count + existing.order.count)
        merged.nextSequence = maxSequence

        var snapshotIDs = Set<String>()
        var keptLiveInPlace = Set<String>()
        var insertedFromCache = false
        for id in snapshot.order {
            guard snapshotIDs.insert(id).inserted,
                  let cachedEntry = snapshot.entries[id]
            else { continue }
            if let liveEntry = existing.entries[id], Self.generatedSequencePrefix(of: id) == nil {
                merged.order.append(id)
                merged.entries[id] = liveEntry
                keptLiveInPlace.insert(id)
            } else {
                merged.order.append(id)
                merged.entries[id] = cachedEntry.normalizedForCache()
                insertedFromCache = true
            }
        }

        var remappedIDs: [String: String] = [:]
        for id in existing.order {
            guard !keptLiveInPlace.contains(id),
                  let liveEntry = existing.entries[id]
            else { continue }
            let targetID: String
            if merged.entries[id] != nil, let prefix = Self.generatedSequencePrefix(of: id) {
                targetID = merged.nextID(prefix: prefix)
                remappedIDs[id] = targetID
            } else {
                targetID = id
            }
            merged.order.append(targetID)
            merged.entries[targetID] = Entry(
                id: targetID, kind: liveEntry.kind, isLive: liveEntry.isLive, unanswered: liveEntry.unanswered,
                sentText: liveEntry.sentText
            )
        }

        merged.activeAssistantID = existing.activeAssistantID.map { remappedIDs[$0] ?? $0 }
        merged.activeThoughtID = existing.activeThoughtID.map { remappedIDs[$0] ?? $0 }
        merged.activeUserID = existing.activeUserID.map { remappedIDs[$0] ?? $0 }
        merged.activePlanID = existing.activePlanID.map { remappedIDs[$0] ?? $0 }
        merged.nextSequence = max(merged.nextSequence, merged.order.count)

        let tab = tab(for: tabID)
        tab.invalidateCache()
        tab.state = merged
        if insertedFromCache {
            tab.isSavedCopy = true
        }
        tab.revision += 1
        bumpContentRevision(forTab: tabID)
        reportLatestItem(tabID: tabID)
        if persistAfter {
            persist(tabID: tabID)
        }
    }

    /// Marks the tab's live session attached and authoritative, clearing the
    /// saved-copy badge while keeping any restored entries intact (for example
    /// after `session/resume`) and scheduling persistence.
    func historyHydrated(tabID: UUID) {
        hydratedTabs.insert(tabID)
        if let tab = tabs[tabID] {
            tab.isSavedCopy = false
            tab.isRestoring = false
        }
        persist(tabID: tabID)
    }

    func flush(tabID: UUID) async {
        while let task = cacheWriteTasks[tabID] {
            await task.value
        }
        await cache?.flush(tabID: tabID)
    }

    func flushAll() async {
        while !cacheWriteTasks.isEmpty {
            let tasks = Array(cacheWriteTasks.values)
            for task in tasks {
                await task.value
            }
        }
        await cache?.flushAll()
    }

    func boundSnapshotReader(tabID: UUID, sessionID: String) -> (@Sendable () -> AntigravityHistoryCache.Snapshot)? {
        guard sessionIDs[tabID] == sessionID else { return nil }
        return snapshotReader(tabID: tabID, sessionID: sessionID)
    }

    func snapshotReader(tabID: UUID, sessionID: String) -> (@Sendable () -> AntigravityHistoryCache.Snapshot)? {
        guard let state = tabs[tabID]?.state else { return nil }
        return { Self.snapshot(state: state, sessionID: sessionID) }
    }

    func snapshot(forTab tabID: UUID, sessionID: String) -> AntigravityHistoryCache.Snapshot? {
        tabs[tabID]?.state.map { Self.snapshot(state: $0, sessionID: sessionID) }
    }

    private nonisolated static func snapshot(
        state: TabState,
        sessionID: String,
        updatedAt: Date = Date()
    ) -> AntigravityHistoryCache.Snapshot {
        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(state.order.count)
        var normalizedEntries: [String: Entry] = [:]
        normalizedEntries.reserveCapacity(state.order.count)
        for id in state.order {
            guard let entry = state.entries[id] else { continue }
            orderedIDs.append(id)
            normalizedEntries[id] = entry.normalizedForCache()
        }
        return AntigravityHistoryCache.Snapshot(
            sessionID: sessionID,
            updatedAt: updatedAt,
            order: orderedIDs,
            entries: normalizedEntries,
            planFilePath: state.planFilePath
        )
    }

    private nonisolated static let generatedSequencePrefixes: Set<String> = [
        "user",
        "assistant",
        "thought",
        "plan"
    ]

    private nonisolated static func generatedSequencePrefix(of id: String) -> String? {
        guard let dash = id.lastIndex(of: "-") else { return nil }
        let prefix = String(id[..<dash])
        guard generatedSequencePrefixes.contains(prefix) else { return nil }
        let suffix = id[id.index(after: dash)...]
        guard let value = Int(suffix), value > 0 else { return nil }
        return prefix
    }

    /// Leaves out numbers so large that counting on from them could overflow.
    /// The agent chooses its own tool call IDs.
    private nonisolated static func sequenceNumber(in id: String) -> Int? {
        guard let dash = id.lastIndex(of: "-") else { return nil }
        let suffix = id[id.index(after: dash)...]
        guard let value = Int(suffix), value > 0, value < Int.max / 2 else { return nil }
        return value
    }

    private func reportLatestItem(tabID: UUID) {
        guard let state = tabs[tabID]?.state else { return }
        let lastEntry = state.order.last.flatMap { state.entries[$0] }
        let entryID = lastEntry?.id
        if let reported = reportedLatestItems[tabID],
           let entryID,
           reported.entryID == entryID,
           lastEntry?.isLive == true {
            return
        }
        let token = lastEntry?.unreadToken
        if let reported = reportedLatestItems[tabID], reported.token == token {
            reportedLatestItems[tabID] = (entryID: entryID, token: token)
            return
        }
        reportedLatestItems[tabID] = (entryID: entryID, token: token)
        onLatestItemChanged?(tabID, token)
    }

    private func bumpContentRevision(forTab tabID: UUID) {
        contentRevisions[tabID, default: 0] &+= 1
    }

    private func persist(tabID: UUID) {
        guard let cache,
              let sessionID = sessionIDs[tabID],
              let tab = tabs[tabID],
              !tabsNotSaving.contains(tabID),
              !tab.isRestoring,
              tab.state != nil,
              let readSnapshot = snapshotReader(tabID: tabID, sessionID: sessionID)
        else { return }
        enqueueCacheOp(.schedule(readSnapshot), forTab: tabID)
    }

    private func enqueueCacheOp(_ op: CacheOp, forTab tabID: UUID) {
        guard let cache else { return }
        pendingCacheOps[tabID] = op
        guard cacheWriteTasks[tabID] == nil else { return }
        cacheWriteTasks[tabID] = Task { [weak self] in
            while let self, let next = self.pendingCacheOps.removeValue(forKey: tabID) {
                switch next {
                case .schedule(let readSnapshot):
                    await cache.schedule(tabID: tabID, readSnapshot: readSnapshot)
                case .remove:
                    await cache.remove(tabID: tabID)
                }
            }
            self?.cacheWriteTasks.removeValue(forKey: tabID)
        }
    }

    func revision(forTab tabID: UUID) -> Int {
        tab(for: tabID).revision
    }

    func latestItemID(forTab tabID: UUID) -> String? {
        tabs[tabID]?.state?.order.last
    }

    func latestUnreadToken(forTab tabID: UUID) -> String? {
        guard let state = tabs[tabID]?.state, let lastID = state.order.last else { return nil }
        return state.entries[lastID]?.unreadToken
    }

    func toolCall(forTab tabID: UUID, id toolCallID: String) -> ToolCallSnapshot? {
        if case .toolCall(let snapshot)? = replayStaging[tabID]?.entries[toolCallID]?.kind {
            return snapshot
        }
        guard case .toolCall(let snapshot)? = tabs[tabID]?.state?.entries[toolCallID]?.kind else { return nil }
        return snapshot
    }

    func planFilePath(forTab tabID: UUID) -> String? {
        if let staged = replayStaging[tabID] { return staged.planFilePath }
        return tabs[tabID]?.state?.planFilePath
    }

    /// Records a discovered plan file path without overwriting one already
    /// detected from tool calls.
    func setPlanFilePathIfUnset(_ path: String, forTab tabID: UUID) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutateUpdate(forTab: tabID) { state in
            guard state.planFilePath == nil else { return nil }
            state.planFilePath = trimmed
            return []
        }
    }

    func transcript(forTab tabID: UUID) -> Transcript? {
        let tab = tab(for: tabID)
        guard let state = tab.state else { return nil }
        defer { tab.changed.removeAll(keepingCapacity: true) }

        if tab.rendered != nil {
            if tab.rendered?.planFilePath != state.planFilePath {
                tab.rendered?.planFilePath = state.planFilePath
            }
            if !tab.changed.isEmpty {
                var needsRebuild = false
                var unpositioned: [String] = []
                for id in tab.changed {
                    let message = state.entries[id].flatMap(Self.chatMessage(from:))
                    if let index = tab.positions[id] {
                        if let message {
                            tab.rendered?.messages[index] = message
                        } else {
                            needsRebuild = true
                            break
                        }
                    } else if message != nil {
                        unpositioned.append(id)
                    }
                }
                if !needsRebuild, !unpositioned.isEmpty {
                    let unpositionedSet = Set(unpositioned)
                    let tailStart = state.order.count - unpositioned.count
                    if tailStart >= 0,
                       state.order[tailStart...].allSatisfy({ unpositionedSet.contains($0) }) {
                        for id in state.order[tailStart...] {
                            guard let message = state.entries[id].flatMap(Self.chatMessage(from:)),
                                  let index = tab.rendered?.messages.count
                            else {
                                needsRebuild = true
                                break
                            }
                            tab.positions[id] = index
                            tab.rendered?.messages.append(message)
                        }
                    } else {
                        needsRebuild = true
                    }
                }
                if needsRebuild {
                    tab.rendered = nil
                }
            }
            if let rendered = tab.rendered {
                return rendered
            }
        }

        tab.positions.removeAll(keepingCapacity: true)
        var messages: [ChatMessage] = []
        messages.reserveCapacity(state.order.count)
        for id in state.order {
            guard let entry = state.entries[id],
                  let message = Self.chatMessage(from: entry)
            else { continue }
            tab.positions[id] = messages.count
            messages.append(message)
        }
        let transcript = Transcript(messages: messages, planFilePath: state.planFilePath)
        tab.rendered = transcript
        return transcript
    }

    /// `written` is the part of `blocks` the user wrote, which Start New Chat
    /// returns if no turn answers it. `sent` is what Antigravity gets, if it
    /// isn't `blocks`. Returns the message's ID.
    @discardableResult
    func recordUserMessage(
        tabID: UUID, blocks: [UserContentBlock], written: [UserContentBlock]? = nil,
        sent: [UserContentBlock]? = nil, id: String? = nil
    ) -> String? {
        let userBlocks = Self.userBlocks(from: blocks)
        guard !userBlocks.isEmpty else { return nil }

        var state = tabs[tabID]?.state ?? TabState()
        var changedIDs = state.closeActiveStreaming(keepPlan: false)
        let entryID = id ?? state.nextID(prefix: "user")
        if state.entries[entryID] == nil {
            state.order.append(entryID)
        }
        state.entries[entryID] = Entry(
            id: entryID, kind: .user(blocks: userBlocks), isLive: false,
            unanswered: written.map { Unanswered(text: Self.userBlocks(from: $0) == userBlocks ? nil : $0.plainText) },
            sentText: sent.map(\.plainText).flatMap { $0 == blocks.plainText ? nil : $0 }
        )
        changedIDs.append(entryID)
        commit(state, forTab: tabID, changedIDs: changedIDs)
        return entryID
    }

    /// What the user wrote in `tabID` that no turn has answered.
    func unansweredMessages(forTab tabID: UUID) -> [[UserContentBlock]] {
        guard let state = tabs[tabID]?.state else { return [] }
        return state.order.compactMap { state.entries[$0]?.unansweredBlocks }
    }

    /// Whether anything came back after message `id`.
    func hasOutput(afterMessage id: String, forTab tabID: UUID) -> Bool {
        guard let state = tabs[tabID]?.state, let index = state.order.lastIndex(of: id) else { return false }
        return state.hasOutput(after: index)
    }

    func markMessageAnswered(tabID: UUID, id: String) {
        guard var state = tabs[tabID]?.state, state.entries[id]?.unanswered != nil else { return }
        state.entries[id]?.unanswered = nil
        commit(state, forTab: tabID, changedIDs: [id])
    }

    /// Whether forgetting `tabID` loses anything but messages Start New Chat
    /// returns. A saved copy still being read counts, since it may.
    func holdsHistoryBeyondUnansweredMessages(forTab tabID: UUID) -> Bool {
        guard let tab = tabs[tabID] else { return false }
        if tab.isRestoring { return true }
        guard let state = tab.state else { return false }
        return state.order.contains { id in
            state.entries[id]?.holdsMoreThanUnanswered == true
        }
    }

    func holdsMessages(forTab tabID: UUID) -> Bool {
        tabs[tabID]?.state?.order.isEmpty == false
    }

    func applySessionUpdate(tabID: UUID, update: JSONValue) {
        guard let kind = update["sessionUpdate"]?.stringValue else { return }
        switch kind {
        case "agent_message_chunk":
            applyAssistantChunk(tabID: tabID, update: update)
        case "agent_thought_chunk":
            applyThoughtChunk(tabID: tabID, update: update)
        case "user_message_chunk":
            applyUserChunk(tabID: tabID, update: update)
        case "tool_call":
            applyToolCall(tabID: tabID, update: update, isInitial: true)
        case "tool_call_update":
            applyToolCall(tabID: tabID, update: update, isInitial: false)
        case "plan":
            applyPlan(tabID: tabID, update: update)
        default:
            break
        }
    }

    func finishAssistantTurn(tabID: UUID) {
        guard let tab = tabs[tabID], var state = tab.state else { return }
        let hadActive = state.activeAssistantID != nil
            || state.activeThoughtID != nil
            || state.activeUserID != nil
            || state.activePlanID != nil
        var changedIDs = state.closeActiveStreaming(keepPlan: false)
        for id in state.order {
            if state.entries[id]?.isLive == true {
                state.entries[id]?.isLive = false
                changedIDs.append(id)
            }
        }
        if !changedIDs.isEmpty {
            commit(state, forTab: tabID, changedIDs: changedIDs)
        } else if hadActive {
            tab.state = state
            persist(tabID: tabID)
        }
    }

    /// Reads the saved copy of `sessionID` unless the tab already shows it. An
    /// unanswered message may be nowhere else.
    func restoreBeforeReplay(tabID: UUID, sessionID: String) async {
        bind(tabID: tabID, sessionID: sessionID)
        guard !holdsMessages(forTab: tabID) else { return }
        await restore(tabID: tabID, sessionID: sessionID)
    }

    func beginReplay(tabID: UUID) {
        replayStaging[tabID] = TabState()
    }

    /// The unanswered messages the replay about to be committed lacks, which
    /// the commit drops. One the replay does hold, still without a reply, stays
    /// unanswered.
    func takeMessagesMissingFromReplay(tabID: UUID) -> [[UserContentBlock]] {
        guard let current = tabs[tabID]?.state, var staged = replayStaging[tabID] else { return [] }
        let match = AntigravityReplayMatch(current: current.orderedEntries, replayed: staged.orderedEntries)
        for (id, unanswered) in match.found {
            guard let index = staged.order.firstIndex(of: id), !staged.hasOutput(after: index) else { continue }
            staged.entries[id]?.unanswered = unanswered
        }
        replayStaging[tabID] = staged
        return match.missing
    }

    func commitReplay(tabID: UUID) {
        let staged = replayStaging.removeValue(forKey: tabID)
        let tab = tab(for: tabID)
        if let staged {
            tab.invalidateCache()
            tab.state = staged
            tab.revision += 1
            bumpContentRevision(forTab: tabID)
            reportLatestItem(tabID: tabID)
            persist(tabID: tabID)
        } else if tab.state == nil {
            tab.invalidateCache()
            tab.state = TabState()
            tab.revision += 1
            bumpContentRevision(forTab: tabID)
            reportLatestItem(tabID: tabID)
            persist(tabID: tabID)
        }
    }

    func restoreReplay(tabID: UUID) {
        replayStaging.removeValue(forKey: tabID)
    }

    func discardReplayAndClear(tabID: UUID) {
        replayStaging.removeValue(forKey: tabID)
        sessionIDs.removeValue(forKey: tabID)
        bindings.removeValue(forKey: tabID)
        tabsNotSaving.remove(tabID)
        hydratedTabs.remove(tabID)
        activeRestores.removeValue(forKey: tabID)
        let tab = tab(for: tabID)
        tab.invalidateCache()
        tab.state = TabState()
        tab.isSavedCopy = false
        tab.isRestoring = false
        tab.hasCompletedRestore = false
        tab.revision += 1
        bumpContentRevision(forTab: tabID)
        reportLatestItem(tabID: tabID)
        enqueueCacheOp(.remove, forTab: tabID)
    }

    /// Deletes the saved copy and saves nothing more until the tab opens a
    /// conversation again. Leaves the chat on screen alone.
    func stopSaving(tabID: UUID) {
        tabsNotSaving.insert(tabID)
        enqueueCacheOp(.remove, forTab: tabID)
    }

    func forget(tabID: UUID, removeCachedHistory: Bool = true) {
        contentRevisions.removeValue(forKey: tabID)
        replayStaging.removeValue(forKey: tabID)
        reportedLatestItems.removeValue(forKey: tabID)
        sessionIDs.removeValue(forKey: tabID)
        bindings.removeValue(forKey: tabID)
        tabsNotSaving.remove(tabID)
        hydratedTabs.remove(tabID)
        activeRestores.removeValue(forKey: tabID)
        if let tab = tabs.removeValue(forKey: tabID) {
            tab.invalidateCache()
            tab.state = nil
            tab.isSavedCopy = false
            tab.isRestoring = false
            tab.hasCompletedRestore = false
            tab.revision = 0
        }
        if removeCachedHistory {
            enqueueCacheOp(.remove, forTab: tabID)
        }
    }

    // MARK: - Update Handlers

    private func mutateUpdate(forTab tabID: UUID, _ body: (inout TabState) -> [String]?) {
        if var staged = replayStaging[tabID] {
            guard body(&staged) != nil else { return }
            replayStaging[tabID] = staged
            return
        }
        var state = tabs[tabID]?.state ?? TabState()
        guard let changedIDs = body(&state) else { return }
        commit(state, forTab: tabID, changedIDs: changedIDs)
    }

    private func applyAssistantChunk(tabID: UUID, update: JSONValue) {
        let extracted = Self.extractContent(from: update["content"])
        guard !extracted.text.isEmpty || !extracted.images.isEmpty else { return }

        mutateUpdate(forTab: tabID) { state in
            var changedIDs = state.closeActiveStreaming(keepAssistant: true)
            if let activeID = state.activeAssistantID,
               case .assistantText(let existingText, let existingImages)? = state.entries[activeID]?.kind {
                state.entries[activeID] = Entry(
                    id: activeID,
                    kind: .assistantText(text: existingText + extracted.text, images: existingImages + extracted.images),
                    isLive: true
                )
                changedIDs.append(activeID)
            } else {
                let id = state.nextID(prefix: "assistant")
                state.order.append(id)
                state.entries[id] = Entry(
                    id: id,
                    kind: .assistantText(text: extracted.text, images: extracted.images),
                    isLive: true
                )
                state.activeAssistantID = id
                changedIDs.append(id)
            }
            return changedIDs
        }
    }

    private func applyThoughtChunk(tabID: UUID, update: JSONValue) {
        let extracted = Self.extractContent(from: update["content"])
        guard !extracted.text.isEmpty else { return }

        mutateUpdate(forTab: tabID) { state in
            var changedIDs = state.closeActiveStreaming(keepThought: true)
            if let activeID = state.activeThoughtID,
               case .thought(let existing)? = state.entries[activeID]?.kind {
                state.entries[activeID] = Entry(
                    id: activeID,
                    kind: .thought(text: existing + extracted.text),
                    isLive: true
                )
                changedIDs.append(activeID)
            } else {
                let id = state.nextID(prefix: "thought")
                state.order.append(id)
                state.entries[id] = Entry(
                    id: id,
                    kind: .thought(text: extracted.text),
                    isLive: true
                )
                state.activeThoughtID = id
                changedIDs.append(id)
            }
            return changedIDs
        }
    }

    private func applyUserChunk(tabID: UUID, update: JSONValue) {
        let extracted = Self.extractContent(from: update["content"])
        guard !extracted.text.isEmpty || !extracted.images.isEmpty else { return }

        mutateUpdate(forTab: tabID) { state in
            var changedIDs = state.closeActiveStreaming(keepUser: true, keepPlan: false)
            if let activeID = state.activeUserID,
               case .user(var blocks)? = state.entries[activeID]?.kind {
                if !extracted.text.isEmpty {
                    if case .markdown(let existing)? = blocks.last {
                        blocks[blocks.count - 1] = .markdown(existing + extracted.text)
                    } else {
                        blocks.append(.markdown(extracted.text))
                    }
                }
                for image in extracted.images {
                    blocks.append(.image(image))
                }
                state.entries[activeID] = Entry(id: activeID, kind: .user(blocks: blocks), isLive: false)
                changedIDs.append(activeID)
            } else {
                var blocks: [UserBlock] = []
                if !extracted.text.isEmpty { blocks.append(.markdown(extracted.text)) }
                for image in extracted.images { blocks.append(.image(image)) }
                let id = state.nextID(prefix: "user")
                state.order.append(id)
                state.entries[id] = Entry(id: id, kind: .user(blocks: blocks), isLive: false)
                state.activeUserID = id
                changedIDs.append(id)
            }
            return changedIDs
        }
    }

    private func applyToolCall(tabID: UUID, update: JSONValue, isInitial: Bool) {
        guard let toolCallID = update["toolCallId"]?.stringValue, !toolCallID.isEmpty else { return }

        mutateUpdate(forTab: tabID) { state in
            var changedIDs: [String] = []
            if state.entries[toolCallID] == nil || isInitial {
                changedIDs.append(contentsOf: state.closeActiveStreaming())
            }

            let isNew = state.entries[toolCallID] == nil
            var snapshot: ToolCallSnapshot
            if case .toolCall(let existing)? = state.entries[toolCallID]?.kind {
                snapshot = existing
            } else {
                snapshot = ToolCallSnapshot(
                    id: toolCallID,
                    title: nil,
                    rawToolName: nil,
                    kind: nil,
                    status: nil,
                    content: [],
                    diffs: [],
                    locations: [],
                    rawInput: nil,
                    rawOutput: nil,
                    workflowRunID: nil,
                    planMarkdown: nil,
                    planFilePath: nil
                )
                state.order.append(toolCallID)
            }

            if let title = update["title"]?.stringValue {
                snapshot.title = title
            }
            if let rawName = update["name"]?.stringValue {
                snapshot.rawToolName = rawName
            }
            if let kind = update["kind"]?.stringValue {
                snapshot.kind = kind
            }
            if let status = update["status"]?.stringValue {
                snapshot.status = status
            }
            if let content = update["content"]?.arrayValue {
                snapshot.content = content
            }
            if let diffs = update["diffs"]?.arrayValue {
                snapshot.diffs = diffs
            }
            if let locations = update["locations"]?.arrayValue {
                snapshot.locations = locations
            }
            if let rawInput = update["rawInput"], rawInput != .null {
                snapshot.rawInput = rawInput
            } else if let args = update["args"], args != .null {
                snapshot.rawInput = args
            }
            if let rawOutput = update["rawOutput"], rawOutput != .null {
                snapshot.rawOutput = rawOutput
            }
            if snapshot.workflowRunID == nil {
                snapshot.workflowRunID = update["rawOutput"].flatMap(AntigravityTranscriptParser.extractWorkflowRunID(from:))
                    ?? update["content"].flatMap(AntigravityTranscriptParser.extractWorkflowRunID(from:))
            }

            let extractedPlan = Self.extractPlanProposal(
                rawInput: snapshot.rawInput,
                content: snapshot.content,
                locations: snapshot.locations
            )
            let canCaptureFromContent = isInitial || isNew || Self.isToolCallLive(status: snapshot.status)
            let effectiveExtractedMarkdown = canCaptureFromContent
                ? extractedPlan.markdown
                : Self.extractPlanProposal(rawInput: snapshot.rawInput).markdown
            let candidateMarkdown = snapshot.planMarkdown ?? effectiveExtractedMarkdown
            if Self.isPlanProposalToolCall(
                rawToolName: snapshot.rawToolName,
                title: snapshot.title,
                kind: snapshot.kind,
                planMarkdown: candidateMarkdown
            ) {
                if snapshot.planMarkdown == nil {
                    snapshot.planMarkdown = effectiveExtractedMarkdown
                }
                if snapshot.planFilePath == nil {
                    snapshot.planFilePath = extractedPlan.filePath
                }
                if let planPath = snapshot.planFilePath {
                    state.planFilePath = planPath
                }
            } else if let artifactPlanPath = Self.extractPlanArtifactFilePath(
                rawToolName: snapshot.rawToolName,
                title: snapshot.title,
                kind: snapshot.kind,
                rawInput: snapshot.rawInput,
                locations: snapshot.locations,
                existingPlanFilePath: state.planFilePath
            ) {
                state.planFilePath = artifactPlanPath
                if snapshot.status == "completed" {
                    PlanFileExistence.invalidate(artifactPlanPath)
                }
            }

            let isLive = Self.isToolCallLive(status: snapshot.status)
            state.entries[toolCallID] = Entry(id: toolCallID, kind: .toolCall(snapshot), isLive: isLive)
            changedIDs.append(toolCallID)
            return changedIDs
        }
    }

    private func applyPlan(tabID: UUID, update: JSONValue) {
        let rawEntries = update["entries"]?.arrayValue ?? []
        let parsed: [PlanEntry] = rawEntries.compactMap { entry in
            guard let content = entry["content"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !content.isEmpty
            else { return nil }
            return PlanEntry(
                content: content,
                status: entry["status"]?.stringValue ?? "pending",
                priority: entry["priority"]?.stringValue
            )
        }
        guard !parsed.isEmpty else { return }

        mutateUpdate(forTab: tabID) { state in
            var changedIDs: [String] = []
            let isLive = parsed.contains { $0.status == "pending" || $0.status == "in_progress" }
            if let activePlanID = state.activePlanID, state.entries[activePlanID] != nil {
                state.entries[activePlanID] = Entry(id: activePlanID, kind: .plan(entries: parsed), isLive: isLive)
                changedIDs.append(activePlanID)
            } else {
                changedIDs.append(contentsOf: state.closeActiveStreaming())
                let id = state.nextID(prefix: "plan")
                state.order.append(id)
                state.entries[id] = Entry(id: id, kind: .plan(entries: parsed), isLive: isLive)
                state.activePlanID = id
                changedIDs.append(id)
            }
            return changedIDs
        }
    }

    private func commit(_ state: TabState, forTab tabID: UUID, changedIDs: [String]?) {
        let tab = tab(for: tabID)
        if let changedIDs, tab.rendered != nil {
            tab.changed.formUnion(changedIDs)
        } else {
            tab.invalidateCache()
        }
        tab.state = state
        tab.revision += 1
        bumpContentRevision(forTab: tabID)
        reportLatestItem(tabID: tabID)
        persist(tabID: tabID)
    }

    // MARK: - Mapping to ChatMessage

    private nonisolated static func splittingSessionNotes(_ block: ChatBlock) -> [ChatBlock] {
        guard case .markdown(let text) = block else { return [block] }
        return InjectedContent.blocksSplittingSessionNotes(text) { [.markdown($0)] } ?? [block]
    }

    private nonisolated static func planMarkdown(from entries: [PlanEntry]) -> String {
        let lines = entries.map { item -> String in
            switch item.status {
            case "completed":
                return "- [x] \(item.content)"
            case "in_progress":
                return "- [ ] **\(item.content)**"
            default:
                return "- [ ] \(item.content)"
            }
        }
        return "## Plan\n\n" + lines.joined(separator: "\n")
    }

    nonisolated static func proseMessage(_ entry: Entry) -> ChatMessage? {
        switch entry.kind {
        case .user(let blocks):
            let chatBlocks = blocks.flatMap { block -> [ChatBlock] in
                switch block {
                case .markdown(let text):
                    return splittingSessionNotes(.markdown(text))
                case .image:
                    return []
                }
            }
            return chatBlocks.isEmpty ? nil : ChatMessage(id: entry.id, role: .user, blocks: chatBlocks, timestamp: nil, isLive: false)
        case .assistantText(let text, _):
            guard !text.isEmpty else { return nil }
            return ChatMessage(id: entry.id, role: .assistant, blocks: [.markdown(text)], timestamp: nil, isLive: false)
        case .plan(let entries):
            guard !entries.isEmpty else { return nil }
            return ChatMessage(id: entry.id, role: .assistant, blocks: [.markdown(planMarkdown(from: entries))], timestamp: nil, isLive: false)
        case .thought, .toolCall:
            return nil
        }
    }

    private static func chatMessage(from entry: Entry) -> ChatMessage? {
        switch entry.kind {
        case .user(let blocks):
            guard !blocks.isEmpty else { return nil }
            let chatBlocks: [ChatBlock] = blocks.flatMap { block -> [ChatBlock] in
                switch block {
                case .markdown(let text):
                    return splittingSessionNotes(.markdown(text))
                case .image(let image):
                    return [.image(image)]
                }
            }
            return ChatMessage(id: entry.id, role: .user, blocks: chatBlocks, timestamp: nil, isLive: false)

        case .assistantText(let text, let images):
            var blocks: [ChatBlock] = []
            if !text.isEmpty { blocks.append(.markdown(text)) }
            for image in images { blocks.append(.image(image)) }
            guard !blocks.isEmpty else { return nil }
            return ChatMessage(id: entry.id, role: .assistant, blocks: blocks, timestamp: nil, isLive: entry.isLive)

        case .thought(let text):
            guard !text.isEmpty else { return nil }
            return ChatMessage(id: entry.id, role: .assistant, blocks: [.thinking(text)], timestamp: nil, isLive: entry.isLive)

        case .toolCall(let snapshot):
            let call = makeToolCall(from: snapshot)
            return ChatMessage(id: entry.id, role: .assistant, blocks: [.toolCall(call)], timestamp: nil, isLive: entry.isLive)

        case .plan(let entries):
            let markdown = planMarkdown(from: entries)
            return ChatMessage(id: entry.id, role: .assistant, blocks: [.markdown(markdown)], timestamp: nil, isLive: entry.isLive)
        }
    }

    private static func makeToolCall(from snapshot: ToolCallSnapshot) -> ToolCall {
        let subagentSpawn = isSubagentSpawn(rawToolName: snapshot.rawToolName, title: snapshot.title)
        let workflow = !subagentSpawn && isWorkflow(rawToolName: snapshot.rawToolName, title: snapshot.title)
        let exitPlan = !subagentSpawn && !workflow && isPlanProposalToolCall(
            rawToolName: snapshot.rawToolName,
            title: snapshot.title,
            kind: snapshot.kind,
            planMarkdown: snapshot.planMarkdown
        )
        let askQuestion = !subagentSpawn && !workflow && !exitPlan && isAskUserQuestion(rawToolName: snapshot.rawToolName, title: snapshot.title)
        let name: String
        if subagentSpawn {
            name = "Agent"
        } else if workflow {
            name = WorkflowLaunch.toolName
        } else if exitPlan {
            name = "ExitPlanMode"
        } else if askQuestion {
            name = "AskUserQuestion"
        } else {
            name = displayToolName(kind: snapshot.kind, title: snapshot.title)
        }
        let detail = toolDetail(
            name: name,
            snapshot: snapshot,
            isSubagentSpawn: subagentSpawn,
            isWorkflow: workflow
        )
        let detailStyle: ToolCallSummary.DetailStyle = ["Bash", "Edit", "Read", "Delete", "Move", "Search"].contains(name)
            ? .code
            : .prose

        let parsedContent = parseToolContent(content: snapshot.content, extraDiffs: snapshot.diffs)
        var input = makeToolInput(snapshot: snapshot, diffs: parsedContent.diffs)
        var interactive: InteractiveToolPayload?

        if exitPlan {
            var planObject = snapshot.rawInput?.objectValue ?? [:]
            if let markdown = snapshot.planMarkdown {
                planObject["plan"] = .string(markdown)
            }
            if let filePath = snapshot.planFilePath {
                planObject["planFilePath"] = .string(filePath)
            }
            if !planObject.isEmpty {
                input = .json(pretty(.object(planObject)))
                interactive = InteractiveToolPayload.decoding(name: "ExitPlanMode", input: planObject)
            }
        }

        let rawOutputExtracted = extractRawOutput(snapshot.rawOutput)
        let contentText = parsedContent.textParts.joined(separator: "\n").nonEmpty
        var resultText = contentText ?? rawOutputExtracted.text
        let resultImages = parsedContent.images + rawOutputExtracted.images

        let didFail = snapshot.status == "failed" || snapshot.status == "error"
        let isFinished = snapshot.status == "completed" || didFail
        if isFinished && resultText == nil && resultImages.isEmpty {
            resultText = didFail ? "Failed" : ""
        }

        let workflowLaunch: WorkflowLaunch?
        if workflow {
            let runID = snapshot.workflowRunID
                ?? snapshot.rawOutput.flatMap(AntigravityTranscriptParser.extractWorkflowRunID(from:))
                ?? AntigravityTranscriptParser.extractWorkflowRunID(from: .array(snapshot.content))
                ?? snapshot.id
            let description = unquotedStringArg(snapshot.rawInput?["Description"])
            let scriptPath = unquotedStringArg(snapshot.rawInput?["ScriptPath"])
                ?? unquotedStringArg(snapshot.rawInput?["scriptPath"])
            workflowLaunch = WorkflowLaunch(
                runID: runID,
                name: description,
                summary: description,
                scriptPath: scriptPath
            )
        } else {
            workflowLaunch = nil
        }

        return ToolCall(
            id: snapshot.id,
            name: name,
            summary: ToolCallSummary(name: name, detail: detail, detailStyle: detailStyle),
            input: input,
            interactive: interactive,
            result: resultText,
            didFail: didFail,
            resultImages: resultImages,
            workflowLaunch: workflowLaunch
        )
    }

    nonisolated static func displayToolName(kind: String?, title: String?) -> String {
        switch kind?.lowercased() {
        case "read": return "Read"
        case "edit": return "Edit"
        case "delete": return "Delete"
        case "move": return "Move"
        case "search": return "Search"
        case "execute": return "Bash"
        case "think": return "Think"
        case "fetch": return "WebFetch"
        case "switch_mode": return "SwitchMode"
        default:
            if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            return "Tool"
        }
    }

    private static func isSubagentSpawn(rawToolName: String?, title: String?) -> Bool {
        let normalizedName = rawToolName?.trimmedNonEmpty?.lowercased()
        let normalizedTitle = title?.trimmedNonEmpty?.lowercased()
        return normalizedName == "invoke_subagent"
            || normalizedTitle?.contains("invoke_subagent") == true
            || normalizedTitle?.hasPrefix("subagent:") == true
    }

    private static func isWorkflow(rawToolName: String?, title: String?) -> Bool {
        let normalizedName = rawToolName?.trimmedNonEmpty?.lowercased()
        let normalizedTitle = title?.trimmedNonEmpty?.lowercased()
        return normalizedName == "run_workflow"
            || normalizedTitle?.contains("run_workflow") == true
            || normalizedTitle?.hasPrefix("workflow:") == true
    }

    nonisolated static func isExitPlanMode(rawToolName: String?, title: String?) -> Bool {
        let normalizedName = rawToolName?.trimmedNonEmpty?.lowercased()
        let normalizedTitle = title?.trimmedNonEmpty?.lowercased()
        return normalizedName == "exitplanmode"
            || normalizedName == "exit_plan_mode"
            || normalizedTitle == "exitplanmode"
            || normalizedTitle == "exit_plan_mode"
    }

    nonisolated static func isPlanProposalToolCall(
        rawToolName: String?,
        title: String?,
        kind: String?,
        planMarkdown: String?
    ) -> Bool {
        isExitPlanMode(rawToolName: rawToolName, title: title)
            || (kind?.lowercased() == "switch_mode" && planMarkdown != nil)
    }

    nonisolated static func isAskUserQuestion(rawToolName: String?, title: String?) -> Bool {
        let normalizedName = rawToolName?.trimmedNonEmpty?.lowercased()
        let normalizedTitle = title?.trimmedNonEmpty?.lowercased()
        return normalizedName == "askuserquestion"
            || normalizedName == "ask_question"
            || normalizedName == "ask_user_question"
            || normalizedTitle == "askuserquestion"
            || normalizedTitle == "ask_question"
            || normalizedTitle == "ask_user_question"
    }

    static func extractPlanProposal(
        rawInput: JSONValue?,
        content: [JSONValue] = [],
        locations: [JSONValue] = []
    ) -> (markdown: String?, filePath: String?) {
        let inputMarkdown = rawInput?["plan"]?.stringValue
            ?? rawInput?["planMarkdown"]?.stringValue
            ?? rawInput?["markdown"]?.stringValue
        let contentMarkdown: String? = {
            let parsed = parseToolContent(content: content, extraDiffs: [])
            return parsed.textParts.joined(separator: "\n").trimmedNonEmpty
        }()
        let markdown = inputMarkdown?.trimmedNonEmpty ?? contentMarkdown

        let filePath = rawInput?["planFilePath"]?.stringValue?.trimmedNonEmpty
            ?? rawInput?["plan_file_path"]?.stringValue?.trimmedNonEmpty
            ?? locations.first?["path"]?.stringValue?.trimmedNonEmpty

        return (markdown, filePath)
    }

    nonisolated static func isPlanArtifactToolCall(
        rawToolName: String?,
        title: String?,
        kind: String?
    ) -> Bool {
        let normalizedName = rawToolName?.trimmedNonEmpty?.lowercased()
        let normalizedTitle = title?.trimmedNonEmpty?.lowercased()
        return normalizedName == "write_file"
            || normalizedName == "edit_file"
            || normalizedTitle == "write_file"
            || normalizedTitle == "edit_file"
            || kind?.lowercased() == "edit"
    }

    nonisolated static func extractPlanArtifactFilePath(
        rawToolName: String?,
        title: String?,
        kind: String?,
        rawInput: JSONValue?,
        locations: [JSONValue] = [],
        existingPlanFilePath: String? = nil
    ) -> String? {
        guard isPlanArtifactToolCall(rawToolName: rawToolName, title: title, kind: kind) else {
            return nil
        }
        guard let rawPath = rawInput?["Path"]?.stringValue?.trimmedNonEmpty
            ?? rawInput?["path"]?.stringValue?.trimmedNonEmpty
            ?? rawInput?["file_path"]?.stringValue?.trimmedNonEmpty
            ?? locations.first?["path"]?.stringValue?.trimmedNonEmpty
        else { return nil }

        let expandedPath = (rawPath as NSString).expandingTildeInPath
        guard let fileName = brainArtifactFileName(for: expandedPath) else {
            return nil
        }

        let metadata = rawInput?["ArtifactMetadata"] ?? rawInput?["artifact_metadata"]
        let requestsFeedback = metadata?["RequestFeedback"]?.boolValue == true
            || metadata?["request_feedback"]?.boolValue == true
        let isUserFacing = metadata?["UserFacing"]?.boolValue == true
            || metadata?["user_facing"]?.boolValue == true
        if requestsFeedback || isUserFacing {
            return expandedPath
        }

        // For edit_file or tool updates whose ArtifactMetadata was stripped,
        // accept brain markdown files named *plan*.md or edits to an already-tracked plan.
        if metadata == nil || metadata == .null {
            if fileName.lowercased().contains("plan") {
                return expandedPath
            }
            if let existingPlanFilePath,
               normalizedArtifactPath(existingPlanFilePath) == normalizedArtifactPath(expandedPath) {
                return expandedPath
            }
        }
        return nil
    }

    /// Returns the basename when `path` is a `.md` file directly inside
    /// `.../brain/<conversation-id>/` (excluding `scratch/`, `.system_generated/`,
    /// hidden files, and `walkthrough.md`).
    nonisolated static func brainArtifactFileName(for path: String) -> String? {
        let components = URL(fileURLWithPath: path).standardized.pathComponents
        guard components.count >= 3 else { return nil }
        let fileName = components[components.count - 1]
        let conversationDir = components[components.count - 2]
        let brainDir = components[components.count - 3]

        guard brainDir == "brain",
              !conversationDir.isEmpty,
              !conversationDir.hasPrefix("."),
              conversationDir.lowercased() != "scratch",
              !fileName.isEmpty,
              !fileName.hasPrefix(".")
        else { return nil }

        let lowered = fileName.lowercased()
        guard lowered.hasSuffix(".md"), lowered != "walkthrough.md" else {
            return nil
        }
        return fileName
    }

    private nonisolated static func normalizedArtifactPath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardized.path
    }

    private static func toolDetail(
        name: String,
        snapshot: ToolCallSnapshot,
        isSubagentSpawn: Bool = false,
        isWorkflow: Bool = false
    ) -> String? {
        let trimmedTitle = snapshot.title?.trimmedNonEmpty
        let loweredTitle = trimmedTitle?.lowercased()
        if isSubagentSpawn {
            let isGeneric = trimmedTitle == nil
                || loweredTitle == "invoke_subagent"
                || loweredTitle == "agent"
                || loweredTitle == "tool"
            if isGeneric,
               let roleOrPrompt = unquotedStringArg(snapshot.rawInput?["Role"])
                   ?? unquotedStringArg(snapshot.rawInput?["Prompt"]).map(firstLine(of:)) {
                return elide(roleOrPrompt)
            }
        }
        if isWorkflow {
            let isGeneric = trimmedTitle == nil
                || loweredTitle == "run_workflow"
                || loweredTitle == "workflow"
                || loweredTitle == "tool"
            if isGeneric,
               let description = unquotedStringArg(snapshot.rawInput?["Description"]) {
                return elide(firstLine(of: description))
            }
        }
        if let trimmedTitle, trimmedTitle != name {
            return elide(firstLine(of: trimmedTitle))
        }
        if let command = commandText(from: snapshot.rawInput) {
            return elide(firstLine(of: command))
        }
        if let path = snapshot.locations.first?["path"]?.stringValue, !path.isEmpty {
            return elide((path as NSString).lastPathComponent)
        }
        return nil
    }

    private static func unquotedStringArg(_ value: JSONValue?) -> String? {
        value?.stringValue.map(AntigravityTranscriptParser.unquoteJSONString)?.trimmedNonEmpty
    }

    private static func makeToolInput(snapshot: ToolCallSnapshot, diffs: [FileDiff]) -> ToolCallInput {
        if !diffs.isEmpty {
            if diffs.count == 1 {
                return .diff(diffs[0])
            }
            let totalLines = diffs.reduce(0) { $0 + $1.lines.count + $1.truncatedLineCount }
            let combined = FileDiff(
                path: nil,
                lines: Array(diffs.flatMap(\.lines).prefix(FileDiffBuilder.maxRenderedLines)),
                truncatedLineCount: max(0, totalLines - FileDiffBuilder.maxRenderedLines)
            )
            return .diff(combined)
        }

        if snapshot.kind?.lowercased() == "execute", let command = commandText(from: snapshot.rawInput) {
            return .code(language: "sh", text: command)
        }

        if let rawInput = snapshot.rawInput, rawInput != .null {
            return .json(pretty(rawInput))
        }

        if !snapshot.locations.isEmpty {
            return .json(pretty(.array(snapshot.locations)))
        }

        return .json("{}")
    }

    private static func parseToolContent(
        content: [JSONValue],
        extraDiffs: [JSONValue]
    ) -> (textParts: [String], images: [ChatImage], diffs: [FileDiff]) {
        var textParts: [String] = []
        var images: [ChatImage] = []
        var diffs: [FileDiff] = []

        for item in content {
            let itemType = item["type"]?.stringValue
            switch itemType {
            case "diff":
                if let diff = makeDiff(from: item) {
                    diffs.append(diff)
                }
            case "content":
                let extracted = extractContent(from: item["content"])
                if !extracted.text.isEmpty { textParts.append(extracted.text) }
                images.append(contentsOf: extracted.images)
            case "terminal":
                if let terminalID = item["terminalId"]?.stringValue, !terminalID.isEmpty {
                    textParts.append("Terminal: \(terminalID)")
                }
            default:
                let extracted = extractContent(from: item)
                if !extracted.text.isEmpty { textParts.append(extracted.text) }
                images.append(contentsOf: extracted.images)
            }
        }

        for diffValue in extraDiffs {
            if let diff = makeDiff(from: diffValue) {
                diffs.append(diff)
            }
        }

        return (textParts, images, diffs)
    }

    private static func makeDiff(from value: JSONValue) -> FileDiff? {
        let path = value["path"]?.stringValue
        if let newText = value["newText"]?.stringValue {
            let oldText = value["oldText"]?.stringValue ?? ""
            return FileDiffBuilder.build(path: path, oldText: oldText, newText: newText)
        }
        if let patch = value["diff"]?.stringValue ?? value["patch"]?.stringValue {
            return UnifiedDiffParser.parse(patch, path: path)
        }
        return nil
    }

    private static func extractRawOutput(_ value: JSONValue?) -> (text: String?, images: [ChatImage]) {
        guard let value, value != .null else { return (nil, []) }
        if case .string(let text) = value {
            return (text.nonEmpty, [])
        }
        let extracted = CodexImageDecoder.extracting(value)
        let text: String?
        if let remaining = extracted.text, remaining != .null {
            if case .string(let string) = remaining {
                text = string.nonEmpty
            } else {
                text = pretty(remaining).nonEmpty
            }
        } else {
            text = nil
        }
        return (text, extracted.images)
    }

    private static func extractContent(from value: JSONValue?) -> (text: String, images: [ChatImage]) {
        guard let value, value != .null else { return ("", []) }
        if case .array(let array) = value {
            var texts: [String] = []
            var images: [ChatImage] = []
            for element in array {
                let part = extractContent(from: element)
                if !part.text.isEmpty { texts.append(part.text) }
                images.append(contentsOf: part.images)
            }
            return (texts.joined(), images)
        }
        if case .string(let text) = value {
            return (text, [])
        }
        guard case .object(let fields) = value else { return ("", []) }
        switch fields["type"]?.stringValue {
        case "text":
            return (fields["text"]?.stringValue ?? "", [])
        case "image":
            let mimeType = fields["mimeType"]?.stringValue ?? "image/png"
            if let data = fields["data"]?.stringValue,
               let image = CodexImageDecoder.inline(data, mediaType: mimeType) {
                return ("", [image])
            }
            if let uri = fields["uri"]?.stringValue,
               let image = CodexImageDecoder.url(uri) {
                return ("", [image])
            }
            return ("", [])
        case "resource_link":
            let label = fields["name"]?.stringValue ?? fields["uri"]?.stringValue ?? ""
            return (label, [])
        case "resource":
            if let text = fields["resource"]?["text"]?.stringValue {
                return (text, [])
            }
            let uri = fields["resource"]?["uri"]?.stringValue ?? ""
            return (uri, [])
        default:
            if let text = fields["text"]?.stringValue {
                return (text, [])
            }
            return ("", [])
        }
    }

    private static func userBlocks(from blocks: [UserContentBlock]) -> [UserBlock] {
        blocks.map { block in
            switch block {
            case .text(let text): .markdown(text)
            case .image(let image): .image(image)
            }
        }
    }

    private static func isToolCallLive(status: String?) -> Bool {
        switch status {
        case nil, "pending", "in_progress":
            return true
        default:
            return false
        }
    }

    private static func commandText(from rawInput: JSONValue?) -> String? {
        guard let rawInput else { return nil }
        return rawInput["command"]?.stringValue
            ?? rawInput["CommandLine"]?.stringValue
            ?? rawInput["cmd"]?.stringValue
    }

    private static func firstLine(of text: String) -> String {
        text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
    }

    private static func elide(_ text: String, maxLength: Int = 60) -> String {
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength)) + "…"
    }

    private static func pretty(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

nonisolated private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
