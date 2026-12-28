import Foundation
import Observation

/// Codex child threads discovered through a parent conversation.
///
/// Child traffic shares the parent's app-server connection, but it is a
/// separate conversation. This store gives every child its own item table so
/// those events can never leak into the root chat.
@MainActor
@Observable
final class CodexSubagentStore {
    static let shared = CodexSubagentStore(cache: .shared, linearActivity: .shared)

    private nonisolated struct Child: Sendable {
        let storeID: UUID
        var path: String?
        var descriptor: SubagentDescriptor?
        var status: TaskStatus
        var modifiedAt: Date?
        var hydrationError: String?
        /// Advances when an event says whether the child is working, never on
        /// output alone, so an older status read knows it lost.
        var lifecycleRevision: Int
        var hasLiveLifecycle: Bool
        var linearRevision = 0
        var readHistory: (@Sendable () -> CodexHistoryCache.Snapshot)?

        func snapshot(threadID: String) -> CodexSubagentHistoryCache.Child {
            .init(threadID: threadID, path: path, description: descriptor?.description,
                  agentType: descriptor?.agentType, toolUseID: descriptor?.toolUseID,
                  model: descriptor?.model, stoppedByUser: descriptor?.stoppedByUser ?? false,
                  status: CodexSubagentStore.offlineStatus(status.rawValue).rawValue, modifiedAt: modifiedAt,
                  entries: readHistory?().entries ?? [])
        }
    }

    private let items = CodexItemStore()
    private let statusEngine: StatusEngine
    private let completionTracker: SubagentCompletionTracker
    private let statusOverrides: SubagentStatusOverrides
    private var children: [UUID: [String: Child]] = [:]
    private var discoveryOrder: [UUID: [String]] = [:]
    private var taskIDs: [UUID: UUID] = [:]
    private let cache: CodexSubagentHistoryCache?
    private let linearActivity: CodexLinearActivity?
    private var parentThreadIDs: [UUID: String] = [:]
    private var bindings: [UUID: UUID] = [:]
    private var restoredTabs: Set<UUID> = []
    private var parentHydratedTabs: Set<UUID> = []
    private var verifiedChildren: [UUID: Set<String>] = [:]
    @ObservationIgnored private var pendingWrites: [UUID: @Sendable () async -> Void] = [:]
    @ObservationIgnored private var cacheWrites: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var transcriptRows: [UUID: SubagentTranscript] = [:]

    init(
        statusEngine: StatusEngine = .shared,
        completionTracker: SubagentCompletionTracker = .shared,
        statusOverrides: SubagentStatusOverrides = .shared,
        cache: CodexSubagentHistoryCache? = nil,
        linearActivity: CodexLinearActivity? = nil
    ) {
        self.cache = cache
        self.linearActivity = linearActivity
        self.statusEngine = statusEngine
        self.completionTracker = completionTracker
        self.statusOverrides = statusOverrides
    }

    /// Restore is independent of app-server startup and scoped to the parent
    /// conversation, never just a child's globally unique thread identifier.
    func restore(tabID: UUID, taskID: UUID, parentThreadID: String) async {
        guard !parentThreadID.isEmpty else { return }
        if let previous = parentThreadIDs[tabID], previous != parentThreadID { forget(tabID: tabID) }
        parentThreadIDs[tabID] = parentThreadID
        taskIDs[tabID] = taskID
        if bindings[tabID] == nil { bindings[tabID] = UUID() }
        guard let cache, let binding = bindings[tabID] else { return }
        let saved = await cache.load(tabID: tabID, parentThreadID: parentThreadID)
        guard !Task.isCancelled, bindings[tabID] == binding else { return }
        let firstRestore = restoredTabs.insert(tabID).inserted
        var restoredOrder: [String] = []
        for savedChild in saved ?? [] where savedChild.threadID != parentThreadID {
            // If the authoritative parent was read first, only children it
            // still references are eligible; removed children stay removed.
            if parentHydratedTabs.contains(tabID), verifiedChildren[tabID]?.contains(savedChild.threadID) != true { continue }
            restoredOrder.append(savedChild.threadID)
            let existed = children[tabID]?[savedChild.threadID] != nil
            var child = ensure(tabID: tabID, threadID: savedChild.threadID, authoritative: false)
            child.path = child.path ?? savedChild.path
            var descriptor = child.descriptor ?? SubagentDescriptor()
            descriptor.description = descriptor.description ?? savedChild.description
            descriptor.agentType = descriptor.agentType ?? savedChild.agentType
            descriptor.toolUseID = descriptor.toolUseID ?? savedChild.toolUseID
            descriptor.model = descriptor.model ?? savedChild.model
            if !existed { descriptor.stoppedByUser = savedChild.stoppedByUser }
            child.descriptor = descriptor.isEmpty ? nil : descriptor
            child.modifiedAt = child.modifiedAt ?? savedChild.modifiedAt
            if !existed || (!child.hasLiveLifecycle && child.status == .notStarted) {
                child.status = Self.offlineStatus(savedChild.status)
                child.hasLiveLifecycle = false
            }
            items.restoreSnapshot(tabID: child.storeID, snapshot: .init(threadID: savedChild.threadID, entries: savedChild.entries))
            store(child, tabID: tabID, threadID: savedChild.threadID)
        }
        if firstRestore, !restoredOrder.isEmpty {
            let restored = Set(restoredOrder)
            discoveryOrder[tabID] = restoredOrder + (discoveryOrder[tabID] ?? []).filter { !restored.contains($0) }
        }
        publish(tabID: tabID)
    }

    /// The parent transcript is authoritative for discovery. Child transcripts
    /// may still be loading and can independently retain their saved content.
    func parentHistoryHydrated(tabID: UUID) {
        parentHydratedTabs.insert(tabID)
        let valid = verifiedChildren[tabID] ?? []
        discoveryOrder[tabID]?.removeAll { !valid.contains($0) }
        for id in children[tabID]?.keys.map({ $0 }) ?? [] where !valid.contains(id) {
            if let removed = children[tabID]?.removeValue(forKey: id) {
                items.forget(tabID: removed.storeID)
                transcriptRows.removeValue(forKey: removed.storeID)
            }
        }
        publish(tabID: tabID)
    }

    func flush(tabID: UUID) async {
        await cacheWrites[tabID]?.value
        await cache?.flush(tabID: tabID)
    }

    private func orderedChildren(tabID: UUID) -> [(String, Child)] {
        guard let children = children[tabID] else { return [] }
        return (discoveryOrder[tabID] ?? []).compactMap { id in children[id].map { (id, $0) } }
    }

    private func persist(tabID: UUID) {
        guard let cache, let parentThreadID = parentThreadIDs[tabID], restoredTabs.contains(tabID) else { return }
        let children = children[tabID] ?? [:]
        let order = discoveryOrder[tabID] ?? []
        pendingWrites[tabID] = {
            await cache.schedule(tabID: tabID, parentThreadID: parentThreadID) {
                order.compactMap { id in children[id]?.snapshot(threadID: id) }
            }
        }
        guard cacheWrites[tabID] == nil else { return }
        cacheWrites[tabID] = Task {
            while let write = pendingWrites.removeValue(forKey: tabID) { await write() }
            cacheWrites.removeValue(forKey: tabID)
        }
    }

    private nonisolated static func offlineStatus(_ raw: String) -> TaskStatus {
        switch TaskStatus(rawValue: raw) {
        case .done: .done
        case .error: .error
        default: .interrupted
        }
    }

    func subagents(forTab tabID: UUID) -> [SubagentTranscript] {
        nativeSubagents(forTab: tabID) + PlumeSubagentPresentation.transcripts(for: tabID)
    }

    func hasWorkingNativeSubagents(forTab tabID: UUID) -> Bool {
        nativeSubagents(forTab: tabID).contains { $0.status == .working }
    }

    private func nativeSubagents(forTab tabID: UUID) -> [SubagentTranscript] {
        let values = orderedChildren(tabID: tabID).map { threadID, child in
            if let row = transcriptRows[child.storeID] { return row }
            var transcript = items.transcript(forTab: child.storeID) ?? Transcript()
            transcript.model = child.descriptor?.model
            transcript.sessionID = threadID
            if let error = child.hydrationError, transcript.messages.isEmpty {
                transcript.messages = [ChatMessage(
                    id: "codex-history-error-\(threadID)", role: .notice,
                    blocks: [.notice(ChatNotice(kind: .error, title: "Could not load subagent history", detail: error))],
                    timestamp: nil
                )]
            }
            let row = SubagentTranscript(
                id: threadID,
                transcript: transcript,
                modifiedAt: child.modifiedAt,
                descriptor: child.descriptor,
                status: child.status,
                provider: .codex
            )
            transcriptRows[child.storeID] = row
            return row
        }
        return statusOverrides.applying(values, tabID: tabID)
    }

    /// Returns every child thread ID referenced by this parent item. Hydration
    /// is deduplicated by the session rather than by this shared store: after
    /// reconnect, cached children still need a fresh read for offline work.
    @discardableResult
    func receiveParentItem(tabID: UUID, taskID: UUID, parentThreadID: String, item: JSONValue, historical: Bool = false) -> [String] {
        let discovered: [String]
        switch item["type"]?.stringValue {
        case "subAgentActivity":
            guard let threadID = item["agentThreadId"]?.stringValue, threadID != parentThreadID else { return [] }
            receiveActivity(tabID: tabID, threadID: threadID, item: item, historical: historical)
            discovered = [threadID]
        case "collabAgentToolCall":
            let receivers = item["receiverThreadIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let stateIDs = item["agentsStates"]?.objectValue?.keys.sorted() ?? []
            var seen: Set<String> = [parentThreadID]
            discovered = (receivers + stateIDs).filter { seen.insert($0).inserted }
            guard !discovered.isEmpty else { return [] }
            receiveLegacyCall(tabID: tabID, threadIDs: discovered, item: item, historical: historical)
        default:
            return []
        }
        taskIDs[tabID] = taskID
        publish(tabID: tabID)
        return discovered
    }

    func receiveChildItem(tabID: UUID, threadID: String, item: JSONValue, turnID: String?, lifecycle: CodexItemStore.ItemLifecycle) {
        let storeID = ensure(tabID: tabID, threadID: threadID).storeID
        items.upsert(tabID: storeID, item: item, turnID: turnID, lifecycle: lifecycle)
        touch(tabID: tabID, threadID: threadID)
    }

    func appendText(tabID: UUID, threadID: String, itemID: String, turnID: String?, type: String, field: String, index: Int? = nil, delta: String) {
        let storeID = ensure(tabID: tabID, threadID: threadID).storeID
        items.appendText(tabID: storeID, itemID: itemID, turnID: turnID, type: type, field: field, index: index, delta: delta)
        touch(tabID: tabID, threadID: threadID)
    }

    func append(tabID: UUID, threadID: String, itemID: String, turnID: String?, field: String, delta: String) {
        let storeID = ensure(tabID: tabID, threadID: threadID).storeID
        items.append(tabID: storeID, itemID: itemID, turnID: turnID, field: field, delta: delta)
        touch(tabID: tabID, threadID: threadID)
    }

    func set(tabID: UUID, threadID: String, itemID: String, turnID: String?, field: String, value: JSONValue) {
        let storeID = ensure(tabID: tabID, threadID: threadID).storeID
        items.set(tabID: storeID, itemID: itemID, turnID: turnID, field: field, value: value)
        touch(tabID: tabID, threadID: threadID)
    }

    func mergeHistory(tabID: UUID, threadID: String, entries: [JSONValue], since revision: Int) {
        let storeID = ensure(tabID: tabID, threadID: threadID).storeID
        items.mergeHistory(tabID: storeID, entries: entries, since: revision)
        items.historyHydrated(tabID: storeID)
        update(tabID: tabID, threadID: threadID, advanceRevision: false) { $0.hydrationError = nil }
        publish(tabID: tabID)
    }

    func revision(tabID: UUID, threadID: String) -> Int {
        items.revision(forTab: ensure(tabID: tabID, threadID: threadID).storeID)
    }

    func lifecycleRevision(tabID: UUID, threadID: String) -> Int {
        ensure(tabID: tabID, threadID: threadID).lifecycleRevision
    }

    func receiveThreadMetadata(tabID: UUID, threadID: String, thread: JSONValue, since revision: Int? = nil) {
        update(tabID: tabID, threadID: threadID, advanceRevision: revision == nil) { child in
            if let source = thread["source"]?["subAgent"]?["thread_spawn"] {
                child.path = child.path ?? Self.agentPath(source["agent_path"])
                var descriptor = child.descriptor ?? SubagentDescriptor()
                descriptor.agentType = descriptor.agentType ?? thread["agentRole"]?.stringValue ?? source["agent_role"]?.stringValue ?? child.path
                descriptor.description = descriptor.description ?? thread["agentNickname"]?.stringValue ?? source["agent_nickname"]?.stringValue
                descriptor.model = descriptor.model ?? thread["model"]?.stringValue
                child.descriptor = descriptor.isEmpty ? nil : descriptor
            }
            if revision == nil || child.lifecycleRevision <= revision! {
                child.status = Self.threadStatus(thread["status"], fallback: child.status)
            }
            if revision == nil || child.status == .working { child.hasLiveLifecycle = true }
        }
        publish(tabID: tabID)
    }

    func workingThreadIDs(tabID: UUID) -> [String] {
        orderedChildren(tabID: tabID).filter { $0.1.status == .working }.map(\.0)
    }

    /// Corrects a child whose turn event never arrived. Any event since
    /// `revision` is newer than this read and wins. A resting child keeps how
    /// its turn ended, which a thread's status doesn't say.
    func reconcileActivity(tabID: UUID, threadID: String, threadStatus: JSONValue?, since revision: Int) {
        guard let child = children[tabID]?[threadID], child.lifecycleRevision == revision else { return }
        let status = Self.threadStatus(threadStatus, fallback: child.status)
        guard (status == .working) != (child.status == .working) else { return }
        update(tabID: tabID, threadID: threadID) {
            $0.status = status
            $0.hasLiveLifecycle = true
        }
        publish(tabID: tabID)
    }

    func hydrationFailed(tabID: UUID, threadID: String, error: Error) {
        update(tabID: tabID, threadID: threadID, advanceRevision: false) { $0.hydrationError = error.localizedDescription }
        publish(tabID: tabID)
    }

    func receiveTurnLifecycle(tabID: UUID, threadID: String, working: Bool, status: String? = nil) {
        update(tabID: tabID, threadID: threadID) { child in
            child.status = working ? .working : Self.status(status, fallback: .done)
            child.hasLiveLifecycle = true
        }
        publish(tabID: tabID)
    }

    func setOverride(_ override: SubagentStatusOverrides.Override?, tabID: UUID, subagentID: String) {
        statusOverrides.set(override, tabID: tabID, subagentID: subagentID)
        publish(tabID: tabID)
    }

    /// The owning app-server is gone. Keep readable transcripts, but release
    /// activity holds until a fresh live thread status confirms more work.
    func connectionClosed(tabID: UUID) {
        let threadIDs = children[tabID]?.keys.map { $0 } ?? []
        for threadID in threadIDs {
            update(tabID: tabID, threadID: threadID, authoritative: false) { child in
                if child.status == .working { child.status = .interrupted }
                child.hasLiveLifecycle = true
            }
        }
        publish(tabID: tabID)
    }

    func forget(tabID: UUID) {
        let forgotten = children.removeValue(forKey: tabID)?.values.map { $0 } ?? []
        discoveryOrder.removeValue(forKey: tabID)
        completionTracker.forget(tabID: tabID)
        for child in forgotten {
            items.forget(tabID: child.storeID)
            transcriptRows.removeValue(forKey: child.storeID)
        }
        taskIDs.removeValue(forKey: tabID)
        parentThreadIDs.removeValue(forKey: tabID)
        bindings.removeValue(forKey: tabID)
        restoredTabs.remove(tabID)
        parentHydratedTabs.remove(tabID)
        verifiedChildren.removeValue(forKey: tabID)
        PlumeSubagentStore.shared.publishActivity(tabID: tabID, nativeWorking: false, statusEngine: statusEngine)
        linearActivity?.replaceChildren(tabID: tabID, evidence: [])
    }

    private func receiveActivity(tabID: UUID, threadID: String, item: JSONValue, historical: Bool) {
        // A message to a child doesn't start a turn. When a follow-up does,
        // the child's own `turn/started` reports it.
        let isLifecycle = item["kind"]?.stringValue != "interacted"
        update(tabID: tabID, threadID: threadID, advanceRevision: isLifecycle) { child in
            child.path = item["agentPath"]?.stringValue ?? child.path
            if child.descriptor == nil, let path = child.path {
                child.descriptor = SubagentDescriptor(agentType: path)
            }
            if !historical || !child.hasLiveLifecycle {
                switch item["kind"]?.stringValue {
                case "started":
                    if !historical { child.status = .working }
                case "interrupted": child.status = .interrupted
                case "completed": child.status = .done
                default: break
                }
            }
            if !historical, isLifecycle { child.hasLiveLifecycle = true }
        }
    }

    private func receiveLegacyCall(tabID: UUID, threadIDs: [String], item: JSONValue, historical: Bool) {
        for threadID in threadIDs {
            update(tabID: tabID, threadID: threadID) { child in
                var descriptor = child.descriptor ?? SubagentDescriptor()
                descriptor.description = descriptor.description ?? item["prompt"]?.stringValue
                descriptor.model = descriptor.model ?? item["model"]?.stringValue
                descriptor.toolUseID = descriptor.toolUseID ?? item["id"]?.stringValue
                child.descriptor = descriptor.isEmpty ? nil : descriptor
                if !historical || !child.hasLiveLifecycle {
                    let status = Self.status(item["agentsStates"]?[threadID]?["status"]?.stringValue, fallback: child.status)
                    if !historical || status != .working { child.status = status }
                }
                if !historical { child.hasLiveLifecycle = true }
            }
        }
    }

    private static func status(_ raw: String?, fallback: TaskStatus) -> TaskStatus {
        switch raw {
        case "pendingInit", "running": .working
        case "completed": .done
        case "interrupted": .interrupted
        case "shutdown": .interrupted
        case "failed", "error", "errored", "notFound": .error
        default: fallback
        }
    }

    private static func threadStatus(_ value: JSONValue?, fallback: TaskStatus) -> TaskStatus {
        switch value?["type"]?.stringValue ?? value?.stringValue {
        case "active": .working
        case "idle": .done
        case "systemError": .error
        case "notLoaded":
            switch fallback {
            case .done, .error, .interrupted: fallback
            default: .interrupted
            }
        default: fallback
        }
    }

    private static func agentPath(_ value: JSONValue?) -> String? {
        value?.stringValue ?? value?.arrayValue?.compactMap(\.stringValue).joined(separator: "/")
    }

    @discardableResult private func ensure(tabID: UUID, threadID: String, authoritative: Bool = true) -> Child {
        if authoritative { verifiedChildren[tabID, default: []].insert(threadID) }
        if let child = children[tabID]?[threadID] { return child }
        let child = Child(storeID: UUID(), path: nil, descriptor: nil, status: .notStarted, modifiedAt: nil, hydrationError: nil, lifecycleRevision: 0, hasLiveLifecycle: false)
        children[tabID, default: [:]][threadID] = child
        discoveryOrder[tabID, default: []].append(threadID)
        return child
    }

    private func update(tabID: UUID, threadID: String, advanceRevision: Bool = true, authoritative: Bool = true, body: (inout Child) -> Void) {
        var child = ensure(tabID: tabID, threadID: threadID, authoritative: authoritative)
        body(&child)
        if advanceRevision { child.lifecycleRevision += 1 }
        child.modifiedAt = .now
        store(child, tabID: tabID, threadID: threadID)
    }

    private func store(_ value: Child, tabID: UUID, threadID: String) {
        var child = value
        child.linearRevision = items.linearRevision(forTab: child.storeID)
        if cache != nil { child.readHistory = items.snapshotReader(tabID: child.storeID, threadID: threadID) }
        transcriptRows.removeValue(forKey: child.storeID)
        children[tabID, default: [:]][threadID] = child
    }

    private func touch(tabID: UUID, threadID: String) {
        var needsPublication = false
        update(tabID: tabID, threadID: threadID, advanceRevision: false) { child in
            needsPublication = child.linearRevision != items.linearRevision(forTab: child.storeID)
            if child.status == .notStarted || !child.hasLiveLifecycle {
                child.status = .working
                child.lifecycleRevision += 1
                needsPublication = true
            }
            child.hasLiveLifecycle = true
        }
        if needsPublication {
            publish(tabID: tabID)
        } else {
            persist(tabID: tabID)
        }
    }

    private func publish(tabID: UUID) {
        let rows = orderedChildren(tabID: tabID).map { threadID, child in
            SubagentTranscript(id: threadID, transcript: Transcript(), modifiedAt: child.modifiedAt,
                               descriptor: child.descriptor, status: child.status, provider: .codex)
        }
        let subagents = statusOverrides.applying(rows, tabID: tabID)
        ChatActivityPacing.keepSubagentPacers(
            tabID: tabID,
            working: Set(subagents.filter { $0.status == .working }.map(\.id))
        )
        linearActivity?.replaceChildren(tabID: tabID, evidence: subagents.flatMap { child in
            guard let storeID = children[tabID]?[child.id]?.storeID else { return [LinearEvidence]() }
            return items.linearEvidence(forTab: storeID, subagent: LinearSubagentRef(id: child.id, label: child.title))
        })
        let historical = Set(subagents.lazy.map(\.id).filter { self.children[tabID]?[$0]?.hasLiveLifecycle == false })
        completionTracker.observe(subagents, tabID: tabID, historicalIDs: historical)
        PlumeSubagentStore.shared.publishActivity(
            tabID: tabID, nativeWorking: subagents.contains { $0.status == .working }, statusEngine: statusEngine
        )
        persist(tabID: tabID)
    }
}
