import Foundation
import SwiftData

/// Stores chat tabs' unread marks on `TaskTab.unreadMessageID`, and brings
/// them back at launch for `UnreadStore` to confirm against each tab's
/// transcript. Terminal tabs store theirs on `TaskTab.terminalUnread`, and
/// come back as they were, with nothing to confirm against.
@MainActor
struct UnreadPersistence {
    var unread: UnreadStore = .shared
    var transcripts: TranscriptStore = .shared
    var codexItems: CodexItemStore = .shared
    var antigravityItems: AntigravityItemStore = .shared
    var codexCache: CodexHistoryCache? = .shared

    static func persists(_ tab: TaskTab) -> Bool {
        tab.kind == .agent && tab.transport == .headless
    }

    func install(tab: @escaping (UUID) -> TaskTab?) {
        unread.onStoredMarkChanged = { tabID, messageID in
            guard let tab = tab(tabID), tab.unreadMessageID != messageID,
                  messageID == nil || Self.persists(tab)
            else { return }
            tab.unreadMessageID = messageID
        }
        // Saved at once: a bell or a glance at the tab may be the only change
        // before a quit, and nothing else would flush it.
        unread.onMarkChanged = { tabID, isUnread in
            guard let tab = tab(tabID), tab.kind == .terminal, tab.terminalUnread != isUnread else { return }
            tab.terminalUnread = isUnread
            try? tab.modelContext?.save()
        }
        transcripts.onLatestMessageChanged = { [unread] tabID, messageID in
            guard let tab = tab(tabID), Self.persists(tab), tab.provider == .claudeCode else { return }
            unread.latestMessageChanged(tabID: tabID, to: messageID)
        }
        codexItems.onLatestItemChanged = { [unread] tabID, itemID in
            guard let tab = tab(tabID), Self.persists(tab), tab.provider == .codex else { return }
            unread.latestMessageChanged(tabID: tabID, to: itemID)
        }
        antigravityItems.onLatestItemChanged = { [unread] tabID, itemID in
            guard let tab = tab(tabID), Self.persists(tab), tab.provider == .antigravity else { return }
            unread.latestMessageChanged(tabID: tabID, to: itemID)
        }
        // A Claude Code tab's transcript read is already on its way. A Codex
        // tab reports items only once its chat mounts.
        unread.onLatestMessageUnknown = { [unread] tabID in
            guard let tab = tab(tabID), Self.persists(tab), tab.provider == .codex,
                  let read = cachedLatestItem(of: tab)
            else { return }
            Task {
                let latest = await read.value
                unread.latestMessageFound(tabID: tabID, messageID: latest)
            }
        }
    }

    /// A Claude Code tab is confirmed by the transcript read its watch runs,
    /// and a tab with no transcript has no latest message. A Codex tab's
    /// items load only when its chat mounts, so its cached snapshot confirms
    /// it instead.
    @discardableResult
    func restore(_ tabs: some Sequence<TaskTab>) -> [Task<Void, Never>] {
        var cacheReads: [Task<Void, Never>] = []
        for tab in tabs {
            restoreTerminalMark(tab)
            guard let messageID = tab.unreadMessageID else { continue }
            guard Self.persists(tab) else {
                tab.unreadMessageID = nil
                continue
            }
            unread.restore(tabID: tab.id, messageID: messageID)
            switch tab.provider {
            case .claudeCode:
                if tab.sessionJSONLPath?.isEmpty ?? true {
                    unread.latestMessageChanged(tabID: tab.id, to: nil)
                }
            case .codex:
                guard let read = cachedLatestItem(of: tab) else {
                    unread.latestMessageChanged(tabID: tab.id, to: nil)
                    continue
                }
                let tabID = tab.id
                cacheReads.append(Task { [unread] in
                    let latest = await read.value
                    guard unread.isAwaitingRestore(tabID: tabID) else { return }
                    unread.latestMessageChanged(tabID: tabID, to: latest)
                })
            case .antigravity:
                unread.latestMessageChanged(tabID: tab.id, to: nil)
            }
        }
        return cacheReads
    }

    /// For tabs whose in-memory marks were dropped while their rows stayed:
    /// an archived task coming back, or one whose worktree removal failed.
    func restoreTerminalMarks(_ tabs: some Sequence<TaskTab>) {
        for tab in tabs { restoreTerminalMark(tab) }
    }

    private func restoreTerminalMark(_ tab: TaskTab) {
        guard tab.terminalUnread else { return }
        if tab.kind == .terminal {
            unread.restoreTerminalMark(tabID: tab.id)
        } else {
            tab.terminalUnread = false
        }
    }

    private func cachedLatestItem(of tab: TaskTab) -> Task<String?, Never>? {
        guard let threadID = tab.agentSessionID, !threadID.isEmpty, let codexCache else { return nil }
        let tabID = tab.id
        return Task { await codexCache.load(tabID: tabID, threadID: threadID)?.entries.last?.stableID }
    }
}
