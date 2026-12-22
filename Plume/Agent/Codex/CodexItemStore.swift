import Foundation
import Observation

/// Live and historical Codex items, indexed by the stable item id.
///
/// Codex's typed item fields are mapped directly to Plume's provider-neutral
/// chat model. They must not pass through `ToolCallSummary`,
/// `ToolCallInputRendering`, `FileDiffBuilder`, or
/// `InteractiveToolPayload.decoding`: those describe Claude Code's tool JSON.
@MainActor
@Observable
final class CodexItemStore {
    static let shared = CodexItemStore(cache: .shared, linearActivity: .shared)

    /// Lifecycle is carried separately from the item payload because some
    /// item types (notably agent messages) have no status field.
    enum ItemLifecycle {
        case snapshot
        case started
        case completed
    }

    fileprivate nonisolated struct Items: Sendable {
        var order: [String] = []
        var values: [String: JSONValue] = [:]
        var revision = 0
        var revisions: [String: Int] = [:]
        var historical: Set<String> = []
        var completed: Set<String> = []
        var completedTurns: Set<String> = []
        var cachedCompletedTurns: Set<String> = []
        var cached: Set<String> = []
        var linearCalls: [String: [LinearEvidence]] = [:]
        var linearOrder: [String] = []
        var linearRevision = 0

        @MainActor
        func message(for id: String) -> ChatMessage? {
            guard let item = values[id] else { return nil }
            let finished = CodexItemStore.turnID(of: id).map { isFinished(turn: $0, item: id) } ?? false
            let isLive = !finished && !historical.contains(id) && !completed.contains(id) && !cached.contains(id)
            return CodexItemStore.message(item, isLive: isLive)
        }

        func isFinished(turn: String, item: String) -> Bool {
            completedTurns.contains(turn) || (cached.contains(item) && cachedCompletedTurns.contains(turn))
        }
    }

    @Observable
    fileprivate final class Tab {
        var items: Items
        @ObservationIgnored var rendered: Transcript?
        @ObservationIgnored var positions: [String: Int] = [:]
        @ObservationIgnored var changed: Set<String> = []

        init(_ items: Items) { self.items = items }

        func update(_ items: Items, key: String) {
            if rendered != nil { changed.insert(key) }
            self.items = items
        }
    }

    // Only insertion and removal invalidate other tabs. Streaming edits
    // invalidate readers of the individual tab's items.
    private var tabs: [UUID: Tab] = [:]

    private func store(_ items: Items, for tabID: UUID, changed key: String? = nil) {
        if let key, let tab = tabs[tabID], !tab.items.cached.contains(key) {
            tab.update(items, key: key)
        } else {
            tabs[tabID] = Tab(items)
        }
        persist(tabID: tabID)
    }
    private(set) var contentRevisions: [UUID: UInt64] = [:]
    private var reportedLinearRevisions: [UUID: Int] = [:]
    private let cache: CodexHistoryCache?
    private let linearActivity: CodexLinearActivity?
    private var threadIDs: [UUID: String] = [:]
    private var bindings: [UUID: UUID] = [:]
    private var hydratedTabs: Set<UUID> = []
    private var savedCopies: Set<UUID> = []
    private var restoredTabs: Set<UUID> = []
    private var restoringTabs: Set<UUID> = []
    @ObservationIgnored private var pendingWrites: [UUID: @Sendable () -> CodexHistoryCache.Snapshot] = [:]
    @ObservationIgnored private var cacheWrites: [UUID: Task<Void, Never>] = [:]
    /// Reports the ID of a tab's last item the first time it is known and
    /// whenever it changes.
    @ObservationIgnored var onLatestItemChanged: ((UUID, String?) -> Void)?
    @ObservationIgnored private var reportedLatestItems: [UUID: String?] = [:]

    init(cache: CodexHistoryCache? = nil, linearActivity: CodexLinearActivity? = nil) {
        self.cache = cache
        self.linearActivity = linearActivity
    }

    func bind(tabID: UUID, threadID: String) {
        guard !threadID.isEmpty, threadIDs[tabID] != threadID else { return }
        if threadIDs[tabID] != nil {
            linearActivity?.replaceParent(tabID: tabID, evidence: [])
            tabs.removeValue(forKey: tabID)
            reportedLinearRevisions.removeValue(forKey: tabID)
            hydratedTabs.remove(tabID)
            restoredTabs.remove(tabID)
            restoringTabs.remove(tabID)
            savedCopies.remove(tabID)
        }
        threadIDs[tabID] = threadID
        bindings[tabID] = UUID()
    }

    func isSavedCopy(forTab tabID: UUID) -> Bool { savedCopies.contains(tabID) }

    /// Whether the history cache finished loading with nothing saved and no
    /// item has arrived since, so only a running app-server could still
    /// supply history.
    func restoreFoundNoHistory(forTab tabID: UUID) -> Bool {
        restoredTabs.contains(tabID) && tabs[tabID] == nil
    }

    /// Whether a history cache load for the tab is in flight.
    func isRestoring(forTab tabID: UUID) -> Bool {
        restoringTabs.contains(tabID)
    }

    func restore(tabID: UUID, threadID: String) async {
        bind(tabID: tabID, threadID: threadID)
        guard let cache, !hydratedTabs.contains(tabID), let binding = bindings[tabID] else {
            persist(tabID: tabID)
            return
        }
        restoringTabs.insert(tabID)
        let snapshot = await cache.load(tabID: tabID, threadID: threadID)
        if bindings[tabID] == binding { restoringTabs.remove(tabID) }
        guard !Task.isCancelled, bindings[tabID] == binding, !hydratedTabs.contains(tabID) else { return }
        restoredTabs.insert(tabID)
        guard let snapshot else {
            persist(tabID: tabID)
            return
        }
        restoreSnapshot(tabID: tabID, snapshot: snapshot)
    }

    /// Shared with offline child history; any live item already present wins.
    func restoreSnapshot(tabID: UUID, snapshot: CodexHistoryCache.Snapshot) {
        guard !hydratedTabs.contains(tabID) else { return }
        var current = tabs[tabID]?.items ?? Items()
        var restoredOrder: [String] = []
        var restoredIDs = Set<String>()
        for entry in snapshot.entries {
            guard restoredIDs.insert(entry.stableID).inserted else { continue }
            restoredOrder.append(entry.stableID)
            // Any existing live/history value wins, including ones that
            // arrived before this async restore began.
            guard current.values[entry.stableID] == nil else { continue }
            current.values[entry.stableID] = normalized(entry.item, stableID: entry.stableID)
            current.cached.insert(entry.stableID)
            if entry.completed { current.completed.insert(entry.stableID) }
            if entry.turnCompleted == true, let id = entry.turnID { current.cachedCompletedTurns.insert(id) }
            if entry.historical { current.historical.insert(entry.stableID) }
            refreshLinearEvidence(key: entry.stableID, in: &current)
        }
        current.order = restoredOrder + current.order.filter { !restoredIDs.contains($0) }
        if !current.cached.isEmpty { savedCopies.insert(tabID) }
        store(current, for: tabID)
    }

    /// Called only after all authoritative history pages were received.
    func historyHydrated(tabID: UUID) {
        hydratedTabs.insert(tabID)
        savedCopies.remove(tabID)
        // Cached-only entries absent from the server no longer belong to its
        // authoritative transcript (for example after a rollback).
        if var items = tabs[tabID]?.items {
            for key in items.cached {
                items.values.removeValue(forKey: key)
                items.completed.remove(key)
                items.historical.remove(key)
                if items.linearCalls.removeValue(forKey: key) != nil {
                    items.linearOrder.removeAll { $0 == key }
                    items.linearRevision += 1
                }
            }
            items.order.removeAll { items.cached.contains($0) }
            items.cached.removeAll()
            items.cachedCompletedTurns.removeAll()
            tabs[tabID] = Tab(items)
        }
        persist(tabID: tabID)
    }

    func flush(tabID: UUID) async {
        await cacheWrites[tabID]?.value
        await cache?.flush(tabID: tabID)
    }

    func boundSnapshotReader(tabID: UUID, threadID: String) -> (@Sendable () -> CodexHistoryCache.Snapshot)? {
        guard threadIDs[tabID] == threadID else { return nil }
        return snapshotReader(tabID: tabID, threadID: threadID)
    }

    func snapshotReader(tabID: UUID, threadID: String) -> (@Sendable () -> CodexHistoryCache.Snapshot)? {
        guard let items = tabs[tabID]?.items else { return nil }
        return { Self.snapshot(items: items, threadID: threadID) }
    }

    func snapshot(tabID: UUID, threadID: String) -> CodexHistoryCache.Snapshot? {
        tabs[tabID].map { Self.snapshot(items: $0.items, threadID: threadID) }
    }

    private nonisolated static func snapshot(items: Items, threadID: String) -> CodexHistoryCache.Snapshot {
        return CodexHistoryCache.Snapshot(threadID: threadID, entries: items.order.compactMap { key in
            guard let item = items.values[key] else { return nil }
            let turnID = Self.turnID(of: key)
            return .init(stableID: key, turnID: turnID, item: item,
                         completed: items.completed.contains(key), historical: items.historical.contains(key),
                         turnCompleted: turnID.flatMap { items.isFinished(turn: $0, item: key) ? true : nil })
        })
    }

    /// The stable ID of the tab's last item, in the form a cached snapshot's
    /// entries carry.
    func latestItemID(forTab tabID: UUID) -> String? {
        tabs[tabID]?.items.order.last
    }

    private func persist(tabID: UUID) {
        contentRevisions[tabID, default: 0] &+= 1
        reportLatestItem(tabID: tabID)
        if let revision = tabs[tabID]?.items.linearRevision, reportedLinearRevisions[tabID] != revision {
            reportedLinearRevisions[tabID] = revision
            linearActivity?.replaceParent(tabID: tabID, evidence: linearEvidence(forTab: tabID))
        }
        guard let cache, let threadID = threadIDs[tabID], tabs[tabID] != nil,
              restoredTabs.contains(tabID) || hydratedTabs.contains(tabID) else { return }
        guard let readSnapshot = snapshotReader(tabID: tabID, threadID: threadID) else { return }
        pendingWrites[tabID] = readSnapshot
        guard cacheWrites[tabID] == nil else { return }
        cacheWrites[tabID] = Task {
            while let read = pendingWrites.removeValue(forKey: tabID) {
                await cache.schedule(tabID: tabID, readSnapshot: read)
            }
            cacheWrites.removeValue(forKey: tabID)
        }
    }

    struct PlanProposal: Equatable {
        let id: String
        let markdown: String
    }

    func replace(tabID: UUID, items: [JSONValue]) {
        var replacement = Items()
        for item in items { upsert(item, turnID: nil, lifecycle: .snapshot, into: &replacement) }
        reportedLinearRevisions.removeValue(forKey: tabID)
        store(replacement, for: tabID)
    }

    func revision(forTab tabID: UUID) -> Int { tabs[tabID]?.items.revision ?? 0 }
    func linearRevision(forTab tabID: UUID) -> Int { tabs[tabID]?.items.linearRevision ?? 0 }

    /// History pages contain `{item, turnId}` entries. Notifications can
    /// arrive while pages are loading; preserve those newer values and rows.
    func mergeHistory(tabID: UUID, entries: [JSONValue], since revision: Int, completedTurns: Set<String> = []) {
        let current = tabs[tabID]?.items ?? Items()
        var page = Items()
        for entry in entries {
            let turnID = entry["turnId"]?.stringValue
            upsert(entry["item"] ?? entry, turnID: turnID, lifecycle: .snapshot, into: &page)
            if let id = entry["item"]?["id"]?.stringValue ?? entry["id"]?.stringValue {
                page.historical.insert(stableID(id, turnID: turnID))
            }
        }

        // Keep the live set and merge each page into it. This supports
        // incremental history paging and preserves notifications received
        // after the captured revision.
        var merged = current
        merged.completedTurns.formUnion(completedTurns)
        for id in page.order {
            guard let value = page.values[id] else { continue }
            if let rawID = value["id"]?.stringValue,
               let separator = rawID.firstIndex(of: "#") {
                let legacyID = String(rawID[rawID.index(after: separator)...])
                migrateLegacy(legacyID, to: id, in: &merged)
            }
            if let liveRevision = merged.revisions[id], liveRevision > revision {
                continue
            }
            if merged.values[id] == nil { merged.order.append(id) }
            merged.cached.remove(id)
            merged.values[id] = value
            merged.revisions[id] = revision
            merged.historical.insert(id)
            if page.completed.contains(id) { merged.completed.insert(id) }
            refreshLinearEvidence(key: id, in: &merged)
        }
        let firstLive = current.order.firstIndex { !current.historical.contains($0) } ?? current.order.count
        reconcileOrder(in: &merged, originalCount: current.order.count, incoming: page.order, historyBoundary: firstLive)
        merged.linearOrder = merged.order.filter { merged.linearCalls[$0] != nil }
        store(merged, for: tabID)
    }

    func completeTurn(tabID: UUID, turnID: String, items: [JSONValue], onlyIfKnown: Bool = false) {
        var current = tabs[tabID]?.items ?? Items()
        if onlyIfKnown, !current.order.contains(where: { Self.turnID(of: $0) == turnID }) { return }
        current.completedTurns.insert(turnID)
        let originalCount = current.order.count
        var seen = Set<String>()
        var incoming: [String] = []
        for item in items {
            guard let id = item["id"]?.stringValue else { continue }
            let key = stableID(id, turnID: turnID)
            guard seen.insert(key).inserted else { continue }
            incoming.append(key)
            upsert(item, turnID: turnID, lifecycle: .snapshot, into: &current)
        }
        if current.order.count > originalCount {
            reconcileOrder(in: &current, originalCount: originalCount, incoming: incoming)
            current.linearOrder = current.order.filter { current.linearCalls[$0] != nil }
        }
        store(current, for: tabID)
    }

    func upsert(tabID: UUID, item: JSONValue, turnID: String? = nil, lifecycle: ItemLifecycle = .snapshot) {
        var items = tabs[tabID]?.items ?? Items()
        guard let id = item["id"]?.stringValue else { return }
        let key = stableID(id, turnID: turnID)
        upsert(item, turnID: turnID, lifecycle: lifecycle, into: &items)
        store(items, for: tabID, changed: key)
    }

    func append(tabID: UUID, itemID: String, turnID: String? = nil, field: String, delta: String) {
        guard var items = tabs[tabID]?.items,
              let key = resolveKey(itemID, turnID: turnID, in: items),
              (!items.completed.contains(key) || items.cached.contains(key)),
              case .object(var object)? = items.values[key]
        else { return }
        object[field] = .string((object[field]?.stringValue ?? "") + delta)
        // `object["id"]` is already the resolved key; do not namespace it a
        // second time when a turn id was supplied for the lookup.
        upsert(.object(object), turnID: nil, lifecycle: .snapshot, into: &items)
        store(items, for: tabID, changed: key)
    }

    /// Stream directly into the row reserved by `item/started`, not the
    /// shared trailing-text overlay: tools may start before prose completes.
    func appendText(tabID: UUID, itemID: String, turnID: String? = nil, type: String, field: String, index: Int? = nil, delta: String) {
        guard !delta.isEmpty else { return }
        var items = tabs[tabID]?.items ?? Items()
        let key = resolveKey(itemID, turnID: turnID, in: items) ?? stableID(itemID, turnID: turnID)
        guard !items.completed.contains(key) || items.cached.contains(key) else { return }
        var object: [String: JSONValue]
        if case .object(let existing)? = items.values[key] {
            object = existing
        } else {
            object = ["id": .string(key), "type": .string(type)]
        }
        if let index {
            guard index >= 0 else { return }
            var parts = object[field]?.arrayValue ?? []
            // Each part index comes from the server; avoid unbounded padding
            // on malformed input while retaining distinct summary paragraphs.
            guard index <= parts.count else { return }
            if index == parts.count { parts.append(.string("")) }
            parts[index] = .string((parts[index].stringValue ?? "") + delta)
            object[field] = .array(parts)
        } else {
            object[field] = .string((object[field]?.stringValue ?? "") + delta)
        }
        upsert(.object(object), turnID: nil, lifecycle: .snapshot, into: &items)
        store(items, for: tabID, changed: key)
    }

    func set(tabID: UUID, itemID: String, turnID: String? = nil, field: String, value: JSONValue) {
        guard var items = tabs[tabID]?.items,
              let key = resolveKey(itemID, turnID: turnID, in: items),
              (!items.completed.contains(key) || items.cached.contains(key)),
              case .object(var object)? = items.values[key]
        else { return }
        object[field] = value
        upsert(.object(object), turnID: nil, lifecycle: .snapshot, into: &items)
        store(items, for: tabID, changed: key)
    }

    func item(tabID: UUID, id: String) -> JSONValue? {
        guard let items = tabs[tabID]?.items, let key = resolveKey(id, turnID: nil, in: items) else { return nil }
        return items.values[key]
    }

    func fileChangeInput(tabID: UUID, itemID: String, turnID: String? = nil) -> [String: JSONValue] {
        guard let items = tabs[tabID]?.items,
              let key = resolveKey(itemID, turnID: turnID, in: items),
              let item = items.values[key]
        else { return [:] }
        let changes = item["changes"]?.arrayValue ?? []
        let patches = changes.compactMap { change -> JSONValue? in
            guard let path = change["path"]?.stringValue,
                  let diff = change["diff"]?.stringValue
            else { return nil }
            return .object(["path": .string(path), "diff": .string(diff)])
        }
        return patches.isEmpty ? [:] : ["changes": .array(patches)]
    }

    func transcript(forTab tabID: UUID) -> Transcript? {
        guard let tab = tabs[tabID] else { return nil }
        let items = tab.items
        defer { tab.changed.removeAll(keepingCapacity: true) }

        // A delta can fill an empty row between two tool calls. Rebuild
        // when visibility changes in the middle or a turn ending moves.
        if tab.rendered != nil {
            for id in tab.changed {
                let message = items.message(for: id)
                if let index = tab.positions[id], var message {
                    message.closesTurn = tab.rendered?.messages[index].closesTurn ?? false
                    tab.rendered?.messages[index] = message
                } else if tab.positions[id] == nil, message == nil {
                    continue
                } else if id == items.order.last, let message,
                          let index = tab.rendered?.messages.count,
                          Self.turnID(of: id).map({ !items.isFinished(turn: $0, item: id) }) ?? true {
                    tab.positions[id] = index
                    tab.rendered?.messages.append(message)
                } else {
                    tab.rendered = nil
                    break
                }
            }
            if let rendered = tab.rendered { return rendered }
        }
        tab.positions.removeAll(keepingCapacity: true)
        var messages: [ChatMessage] = []
        var endings: [String: Int] = [:]
        for id in items.order {
            guard let message = items.message(for: id) else { continue }
            if let turn = Self.turnID(of: id), items.isFinished(turn: turn, item: id) {
                endings[turn] = messages.count
            }
            tab.positions[id] = messages.count
            messages.append(message)
        }
        for index in endings.values { messages[index].closesTurn = true }
        let transcript = Transcript(messages: messages)
        tab.rendered = transcript
        return transcript
    }

    func linearEvidence(forTab tabID: UUID, subagent: LinearSubagentRef? = nil) -> [LinearEvidence] {
        guard let items = tabs[tabID]?.items else { return [] }
        return items.linearOrder.flatMap { key in
            (items.linearCalls[key] ?? []).map {
                LinearEvidence(identifier: $0.identifier, tool: $0.tool, requestedState: $0.requestedState,
                               subagent: subagent, outcome: $0.outcome)
            }
        }
    }

    private func refreshLinearEvidence(key: String, in items: inout Items) {
        guard let item = items.values[key], item["type"]?.stringValue == "mcpToolCall",
              let server = item["server"]?.stringValue, let tool = item["tool"]?.stringValue,
              LinearActivityScanner.toolName(server: server, tool: tool) != nil else { return }
        let call = ToolCall(
            id: key, name: "mcp__\(server)__\(tool)", summary: ToolCallSummary(name: "MCP"),
            input: .json(Self.pretty(item["arguments"])),
            result: Self.prettyResult(item["result"] ?? item["error"])
                ?? (items.completed.contains(key) || item["status"]?.stringValue == "failed" ? "{}" : nil),
            didFail: item["status"]?.stringValue == "failed" || item["error"].map { $0 != .null } == true
                || item["result"]?["isError"]?.boolValue == true
        )
        let evidence = LinearActivityScanner.scan(call, subagent: nil)
        if items.linearCalls[key] != evidence {
            if items.linearCalls[key] == nil { items.linearOrder.append(key) }
            items.linearCalls[key] = evidence
            items.linearRevision += 1
        }
    }

    /// Whether the user or the parent session wrote any of the item, rather
    /// than only another agent or Plume.
    static func isAskedFor(userMessage item: JSONValue) -> Bool {
        let content = item["content"]?.arrayValue ?? []
        if content.contains(where: { ["image", "localImage"].contains($0["type"]?.stringValue) }) { return true }
        let text = content.compactMap { $0["text"]?.stringValue }.joined(separator: "\n\n")
        guard !ChildSessionFormats.holdsMessageFromParent(text),
              let runs = InjectedContent.splittingSessionNotes(text)
        else { return true }
        return runs.contains { if case .text = $0 { true } else { false } }
    }

    /// Whether Codex runs the call itself, so the model reads its result in a
    /// further request. The server runs a web search inside one reply.
    static func isLocalToolCall(_ type: String) -> Bool {
        switch type {
        case "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "collabAgentToolCall", "imageView", "sleep": true
        default: false
        }
    }

    func latestPendingPlan(forTab tabID: UUID) -> PlanProposal? {
        // A saved suffix may contain a later reply that settled a live plan.
        // Wait for authoritative history before offering any proposal action.
        guard !savedCopies.contains(tabID) else { return nil }
        guard let items = tabs[tabID]?.items else { return nil }
        for id in items.order.indices.reversed() {
            let key = items.order[id]
            guard let item = items.values[key], !items.cached.contains(key) else { continue }
            // A later message from the user or the parent already acted on it.
            if item["type"]?.stringValue == "userMessage" {
                if Self.isAskedFor(userMessage: item) { return nil }
                continue
            }
            // History snapshots are settled by definition, even though the
            // plan item schema has no status field. Live proposals still wait
            // for `item/completed` before becoming actionable.
            guard (items.completed.contains(key) || items.historical.contains(key)),
                  item["type"]?.stringValue == "plan",
                  let markdown = item["text"]?.stringValue ?? item["proposed_plan"]?.stringValue,
                  !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            return PlanProposal(id: key, markdown: markdown)
        }
        return nil
    }

    private func reportLatestItem(tabID: UUID) {
        guard tabs[tabID] != nil else { return }
        let latest = latestItemID(forTab: tabID)
        if let reported = reportedLatestItems[tabID], reported == latest { return }
        reportedLatestItems[tabID] = latest
        onLatestItemChanged?(tabID, latest)
    }

    func forget(tabID: UUID) {
        contentRevisions.removeValue(forKey: tabID)
        // Archive/close clears live state while retaining offline history.
        tabs.removeValue(forKey: tabID)
        linearActivity?.replaceParent(tabID: tabID, evidence: [])
        reportedLinearRevisions.removeValue(forKey: tabID)
        reportedLatestItems.removeValue(forKey: tabID)
        bindings.removeValue(forKey: tabID)
        threadIDs.removeValue(forKey: tabID)
        hydratedTabs.remove(tabID)
        restoredTabs.remove(tabID)
        restoringTabs.remove(tabID)
        savedCopies.remove(tabID)
    }

    private func upsert(_ item: JSONValue, turnID: String?, lifecycle: ItemLifecycle, into items: inout Items) {
        guard let id = item["id"]?.stringValue else { return }
        let key = stableID(id, turnID: turnID)
        if items.cached.remove(key) != nil {
            items.completed.remove(key)
            items.historical.remove(key)
        }
        if items.completed.contains(key), lifecycle != .completed { return }
        let normalized = normalized(item, stableID: key)
        let value: JSONValue
        if let existing = items.values[key] {
            switch lifecycle {
            case .started: value = mergeStarted(existing: existing, incoming: normalized)
            case .completed: value = mergeCompleted(existing: existing, incoming: normalized)
            case .snapshot: value = normalized
            }
        } else {
            value = normalized
        }
        if items.values[key] == nil { items.order.append(key) }
        items.values[key] = value
        items.revision += 1
        items.revisions[key] = items.revision
        if lifecycle == .completed || item["status"]?.stringValue == "completed" {
            items.completed.insert(key)
        }
        refreshLinearEvidence(key: key, in: &items)
    }

    private func resolveKey(_ itemID: String, turnID: String?, in items: Items) -> String? {
        let direct = stableID(itemID, turnID: turnID)
        if items.values[direct] != nil { return direct }
        guard turnID == nil else { return nil }
        let suffix = "#\(itemID)"
        let matches = items.order.filter { $0.hasSuffix(suffix) }
        return matches.count == 1 ? matches[0] : nil
    }

    private func stableID(_ itemID: String, turnID: String?) -> String {
        Self.messageID(itemID: itemID, turnID: turnID)
    }

    /// The id of the chat message an item renders as.
    nonisolated static func messageID(itemID: String, turnID: String?) -> String {
        guard let turnID, !turnID.isEmpty else { return itemID }
        return "\(turnID)#\(itemID)"
    }

    private nonisolated static func turnID(of key: String) -> String? {
        key.firstIndex(of: "#").map { String(key[..<$0]) }
    }

    private func normalized(_ item: JSONValue, stableID: String) -> JSONValue {
        guard case .object(var object) = item else { return item }
        object["id"] = .string(stableID)
        return .object(object)
    }

    private func mergeStarted(existing: JSONValue, incoming: JSONValue) -> JSONValue {
        guard case .object(let old) = existing, case .object(var new) = incoming else { return incoming }
        for (key, value) in old {
            guard let current = new[key] else { new[key] = value; continue }
            if case .string(let currentText) = current,
               currentText.isEmpty,
               case .string(let oldText) = value,
               !oldText.isEmpty {
                new[key] = value
            } else if case .array(let currentArray) = current,
                      currentArray.isEmpty,
                      case .array(let oldArray) = value,
                      !oldArray.isEmpty {
                new[key] = value
            }
        }
        return .object(new)
    }

    private func mergeCompleted(existing: JSONValue, incoming: JSONValue) -> JSONValue {
        guard case .object(let old) = existing, case .object(var new) = incoming else { return incoming }
        for (key, value) in old where new[key] == nil { new[key] = value }
        return .object(new)
    }

    /// History and turn completion can supply a missing steer after its reply
    /// streamed. Keep live rows in place and use them to position the gaps.
    private func reconcileOrder(in items: inout Items, originalCount: Int, incoming: [String], historyBoundary: Int? = nil) {
        guard items.order.count > originalCount, originalCount > 0 else { return }
        let original = items.order.prefix(originalCount)
        let positions = Dictionary(uniqueKeysWithValues: original.enumerated().map { ($1, $0) })
        var insertions: [Int: [String]] = [:]
        var missing: [String] = []
        var anchor: Int?
        for key in incoming {
            guard let index = positions[key] else {
                missing.append(key)
                continue
            }
            if !missing.isEmpty {
                let before = anchor == nil ? min(historyBoundary ?? index, index) : index
                insertions[before, default: []].append(contentsOf: missing)
                missing = []
            }
            anchor = index
        }
        if !missing.isEmpty {
            var end = max(historyBoundary ?? originalCount, anchor.map { $0 + 1 } ?? 0)
            if let last = missing.last, let turn = Self.turnID(of: last),
               let index = original.lastIndex(where: { Self.turnID(of: $0) == turn }) {
                end = index + 1
            }
            insertions[end, default: []].append(contentsOf: missing)
        }
        var order: [String] = []
        for index in original.indices {
            if let gap = insertions[index] { order.append(contentsOf: gap) }
            order.append(original[index])
        }
        if let tail = insertions[originalCount] { order.append(contentsOf: tail) }
        items.order = order
    }

    private func migrateLegacy(_ legacyID: String, to id: String, in items: inout Items) {
        guard legacyID != id,
              items.values[id] == nil,
              let value = items.values.removeValue(forKey: legacyID)
        else { return }
        if let index = items.order.firstIndex(of: legacyID) { items.order[index] = id }
        items.values[id] = normalized(value, stableID: id)
        items.linearCalls[id] = items.linearCalls.removeValue(forKey: legacyID)
        if let index = items.linearOrder.firstIndex(of: legacyID) { items.linearOrder[index] = id }
        items.linearRevision += 1
        items.revisions[id] = items.revisions.removeValue(forKey: legacyID)
        if items.historical.remove(legacyID) != nil { items.historical.insert(id) }
        if items.completed.remove(legacyID) != nil { items.completed.insert(id) }
    }

    private static func message(_ item: JSONValue, isLive: Bool) -> ChatMessage? {
        guard let id = item["id"]?.stringValue,
              let type = item["type"]?.stringValue
        else { return nil }

        switch type {
        case "userMessage":
            let blocks = userBlocks(item["content"]?.arrayValue ?? [])
            guard !blocks.isEmpty else { return nil }
            return ChatMessage(id: id, role: .user, blocks: blocks, timestamp: nil)
        case "agentMessage", "plan":
            return replyMessage(item, id: id, type: type, isLive: isLive)
        case "reasoning":
            let summary = strings(item["summary"]).joined(separator: "\n")
            let content = strings(item["content"]).joined(separator: "\n")
            return textMessage(id: id, role: .assistant, block: .thinking(summary.isEmpty ? content : summary), isLive: isLive)
        case "contextCompaction":
            return notice(id: id, kind: .compaction, title: "Conversation compacted")
        case "enteredReviewMode":
            return notice(id: id, kind: .info, title: "Entered review mode", detail: item["review"]?.stringValue)
        case "exitedReviewMode":
            return notice(id: id, kind: .info, title: "Exited review mode", detail: item["review"]?.stringValue)
        case "hookPrompt":
            let detail = (item["fragments"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
            return notice(id: id, kind: .info, title: "Hook prompt", detail: detail)
        case "subAgentActivity":
            // CodexSubagentStore renders this child in the shared subagent
            // surface. Keeping an inline notice as well duplicates every
            // lifecycle transition in the root conversation.
            return nil
        default:
            guard let call = toolCall(item, type: type, id: id) else { return nil }
            return ChatMessage(id: id, role: .assistant, blocks: [.toolCall(call)], timestamp: nil, isLive: isLive)
        }
    }

    private static func toolCall(_ item: JSONValue, type: String, id: String) -> ToolCall? {
        switch type {
        case "commandExecution":
            let command = item["command"]?.stringValue ?? ""
            let exit = item["exitCode"]?.intValue.map { "Exit code \($0)" }
            return call(id, "Bash", summary: summarize("Bash", command), lines: ToolCallDescriber.lines(name: "Bash", input: ["command": .string(command)]), input: .code(language: "sh", text: command), result: joined(exit, item["aggregatedOutput"]?.stringValue))
        case "fileChange":
            let changes = item["changes"]?.arrayValue ?? []
            let blocks = changes.map { change -> FileDiff in
                UnifiedDiffParser.parse(change["diff"]?.stringValue ?? "", path: change["path"]?.stringValue)
            }
            let combined = FileDiff(
                path: blocks.count == 1 ? blocks.first?.path : nil,
                lines: Array(blocks.flatMap(\.lines).prefix(FileDiffBuilder.maxRenderedLines)),
                truncatedLineCount: max(0, blocks.reduce(0) { $0 + $1.lines.count + $1.truncatedLineCount } - FileDiffBuilder.maxRenderedLines)
            )
            let paths = changes.compactMap { $0["path"]?.stringValue }.joined(separator: ", ")
            let lines = ToolCallDescriber.fileChange(
                paths: changes.compactMap { $0["path"]?.stringValue },
                counts: blocks.allSatisfy({ $0.truncatedLineCount == 0 })
                    ? (blocks.reduce(0) { $0 + $1.addedCount }, blocks.reduce(0) { $0 + $1.removedCount }) : nil
            )
            return call(id, "Edit", summary: summarize("Edit", paths), lines: lines, input: .diff(combined), result: item["status"]?.stringValue)
        case "mcpToolCall":
            let server = item["server"]?.stringValue ?? "MCP"
            let tool = item["tool"]?.stringValue ?? "tool"
            let output = CodexImageDecoder.extracting(item["result"] ?? item["error"])
            let status = item["status"]?.stringValue
            return ToolCall(
                id: id, name: "mcp__\(server)__\(tool)",
                summary: ToolCallSummary(
                    name: "MCP", detail: "\(server).\(tool)", detailStyle: .prose,
                    lines: ToolCallDescriber.lines(name: "mcp__\(server)__\(tool)", input: item["arguments"]?.objectValue ?? [:])
                ),
                input: .json(pretty(item["arguments"])),
                result: prettyResult(output.text) ?? (status == "completed" || status == "failed" ? "{}" : nil),
                didFail: status == "failed" || item["error"].map { $0 != .null } == true
                    || item["result"]?["isError"]?.boolValue == true,
                resultImages: output.images
            )
        case "dynamicToolCall":
            let namespace = item["namespace"]?.stringValue.map { "\($0)." } ?? ""
            let tool = item["tool"]?.stringValue ?? "Tool"
            if let childCall = plumeToolCall(item, id: id) { return childCall }
            let output = CodexImageDecoder.extracting(item["contentItems"])
            return call(id, tool, summary: namespace + tool, input: .json(pretty(item["arguments"])), result: prettyResult(output.text), images: output.images)
        case "collabAgentToolCall":
            let tool = item["tool"]?.stringValue ?? "Agent"
            return call(id, "Agent", summary: "Agent(\(tool))", input: .json(pretty(item["prompt"])), result: prettyResult(item["agentsStates"] ?? item["status"]))
        case "webSearch":
            let query = item["query"]?.stringValue ?? ""
            return call(id, "WebSearch", summary: summarize("WebSearch", query), lines: ToolCallDescriber.lines(name: "WebSearch", input: ["query": .string(query)]), input: .json(pretty(item["action"])), result: prettyResult(item["results"]))
        case "plan":
            return call(id, "Plan", summary: "Plan", input: .json("{}"), result: item["text"]?.stringValue)
        case "functionCallOutput":
            let name = item["name"]?.stringValue ?? "Function output"
            return call(id, name, summary: name, input: .json("{}"), result: prettyResult(item["output"]))
        case "imageView":
            let path = item["path"]?.stringValue ?? ""
            let image = CodexImageDecoder.local(path)
            return call(id, "Read", summary: summarize("View image", (path as NSString).lastPathComponent), input: .json(pretty(.object(["path": .string(path)]))), result: image == nil ? "Image unavailable: \(path)" : nil, images: image.map { [$0] } ?? [])
        case "imageGeneration":
            let prompt = item["revisedPrompt"]?.stringValue ?? ""
            let image = CodexImageDecoder.inline(item["result"]?.stringValue) ?? CodexImageDecoder.local(item["savedPath"]?.stringValue)
            return call(id, "ImageGeneration", summary: "Generate image", input: .json(pretty(.object(["prompt": .string(prompt)]))), result: prettyResult(item["failure"]) ?? item["savedPath"]?.stringValue ?? (image == nil ? "Image unavailable" : nil), images: image.map { [$0] } ?? [])
        case "sleep":
            let duration = item["durationMs"]?.intValue ?? 0
            return call(id, "Wait", summary: "Wait(\(duration) ms)", input: .json("{}"), result: nil)
        default:
            return nil
        }
    }

    private nonisolated static func call(_ id: String, _ name: String, summary: String, lines: ToolCallLines? = nil, input: ToolCallInput, result: String?, images: [ChatImage] = []) -> ToolCall {
        let detail = summary == name ? nil : summary
        let detailStyle: ToolCallSummary.DetailStyle = ["Bash", "Edit", "Read"].contains(name) ? .code : .prose
        return ToolCall(
            id: id,
            name: name,
            summary: ToolCallSummary(name: name, detail: detail, detailStyle: detailStyle, lines: lines),
            input: input,
            result: result,
            resultImages: images
        )
    }

    nonisolated static func proseMessage(_ entry: CodexHistoryCache.Entry) -> ChatMessage? {
        let item = entry.item
        let id = entry.stableID
        guard let type = item["type"]?.stringValue else { return nil }
        switch type {
        case "userMessage":
            let blocks = (item["content"]?.arrayValue ?? []).flatMap { value -> [ChatBlock] in
                guard value["type"]?.stringValue == "text", let text = value["text"]?.stringValue else { return [] }
                return userTextBlocks(text)
            }
            return blocks.isEmpty ? nil : ChatMessage(id: id, role: .user, blocks: blocks, timestamp: nil)
        case "dynamicToolCall":
            guard let call = plumeToolCall(item, id: id) else { return nil }
            if CodexAgentTool(rawValue: call.name) != nil, call.agentMessageSend == nil { return nil }
            return ChatMessage(id: id, role: .assistant, blocks: [.toolCall(call)], timestamp: nil)
        default:
            return replyMessage(item, id: id, type: type, isLive: false)
        }
    }

    private nonisolated static func replyMessage(_ item: JSONValue, id: String, type: String, isLive: Bool) -> ChatMessage? {
        switch type {
        case "agentMessage":
            var message = textMessage(id: id, role: .assistant, block: .markdown(item["text"]?.stringValue ?? ""), isLive: isLive)
            message?.replyPhase = item["phase"]?.stringValue.flatMap(ChatMessage.ReplyPhase.init(rawValue:))
            return message
        case "plan":
            let text = item["text"]?.stringValue ?? item["proposed_plan"]?.stringValue ?? ""
            return textMessage(
                id: id,
                role: .assistant,
                block: .markdown(text.isEmpty ? "" : "## Plan\n\n" + text),
                isLive: isLive
            )
        default: return nil
        }
    }

    private nonisolated static func userTextBlocks(_ text: String) -> [ChatBlock] {
        InjectedContent.blocksSplittingSessionNotes(text) { [userTextBlock($0)] } ?? [userTextBlock(text)]
    }

    private nonisolated static func plumeToolCall(_ item: JSONValue, id: String) -> ToolCall? {
        guard item["namespace"]?.stringValue == nil, let tool = item["tool"]?.stringValue,
              PlumeMCPTool.allCases.contains(where: { $0.codexName == tool }) || CodexAgentTool(rawValue: tool) != nil
        else { return nil }
        let arguments = item["arguments"]?.objectValue ?? [:]
        let text = item["contentItems"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
        var childCall = call(
            id, tool, summary: tool, lines: ToolCallDescriber.lines(name: tool, input: arguments),
            input: plumeToolInput(tool, arguments: arguments),
            // A send draws as a bubble only once it has a result.
            result: text?.nonEmpty ?? (item["success"] == .bool(true) || item["status"]?.stringValue == "completed" ? "" : nil)
        )
        childCall.didFail = item["success"] == .bool(false)
        childCall.agentMessageSend = AgentMessageSend(name: tool, input: arguments, result: text)
        return childCall
    }

    /// The row's lines say all that an agent tool's arguments do, but for a message's text.
    private nonisolated static func plumeToolInput(_ tool: String, arguments: [String: JSONValue]) -> ToolCallInput {
        guard let tool = CodexAgentTool(rawValue: tool) else { return .json(pretty(.object(arguments))) }
        guard tool == .messageAgent, let text = arguments["text"]?.stringValue?.nonEmpty else { return .json("{}") }
        return .code(language: "markdown", text: text)
    }

    private nonisolated static func textMessage(id: String, role: ChatMessage.Role, block: ChatBlock, isLive: Bool = false) -> ChatMessage? {
        switch block {
        case .markdown(let text) where text.isEmpty: return nil
        case .thinking(let text) where text.isEmpty: return nil
        default: return ChatMessage(id: id, role: role, blocks: [block], timestamp: nil, isLive: isLive && role == .assistant)
        }
    }

    private static func notice(id: String, kind: ChatNotice.Kind, title: String, detail: String? = nil) -> ChatMessage {
        ChatMessage(id: id, role: .notice, blocks: [.notice(.init(kind: kind, title: title, detail: detail))], timestamp: nil)
    }

    private static func userBlocks(_ content: [JSONValue]) -> [ChatBlock] {
        content.flatMap { value -> [ChatBlock] in
            switch value["type"]?.stringValue {
            case "text":
                guard let text = value["text"]?.stringValue else { return [] }
                return userTextBlocks(text)
            case "skill":
                let name = value["name"]?.stringValue ?? "Skill"
                return [.injected(.skill(name: name), text: value["path"]?.stringValue ?? "")]
            case "mention":
                return [.injected(.systemNote, text: "Mention: \(value["name"]?.stringValue ?? value["path"]?.stringValue ?? "")")]
            case "image":
                if let image = CodexImageDecoder.url(value["url"]?.stringValue) { return [.image(image)] }
                let url = value["url"]?.stringValue ?? ""
                return [.injected(.systemNote, text: url.hasPrefix("data:") ? "Image could not be decoded" : "Image unavailable: \(url)")]
            case "localImage":
                if let image = CodexImageDecoder.local(value["path"]?.stringValue) { return [.image(image)] }
                return [.injected(.systemNote, text: "Image unavailable: \(value["path"]?.stringValue ?? "unknown path")")]
            case "audio":
                return [.injected(.systemNote, text: value["url"]?.stringValue ?? "Attachment")]
            case "localAudio":
                return [.injected(.systemNote, text: value["path"]?.stringValue ?? "Attachment")]
            default: return []
            }
        }
    }

    private nonisolated static func userTextBlock(_ text: String) -> ChatBlock {
        let kind = InjectedContent.classify(text: text, isMeta: false)
        return kind.isUserProse ? .markdown(kind.bodyText(text)) : .injected(kind, text: text)
    }

    private static func strings(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func summarize(_ name: String, _ detail: String) -> String {
        let line = detail.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? detail
        guard !line.isEmpty else { return name }
        let limit = ToolCallSummary.maxFullDetailLength
        return "\(name)(\(line.count > limit ? String(line.prefix(limit)) + "…" : line))"
    }

    private static func joined(_ first: String?, _ second: String?) -> String? {
        [first, second].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n").nonEmpty
    }

    private static func prettyResult(_ value: JSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        return pretty(value).nonEmpty
    }

    private nonisolated static func pretty(_ value: JSONValue?) -> String {
        guard let value,
              let data = try? JSONEncoder.pretty.encode(value)
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

nonisolated private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

nonisolated private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
