import Foundation
import SwiftUI

/// What a tab's content needs before it counts as ready to show.
enum ContentReadinessKind: Equatable {
    /// A headless chat, which mounts in stages and may wait on its transcript.
    case chat
    /// Everything else: ready once its task's content has mounted.
    case mounted
}

/// What a mounted chat surface expects of its list.
enum ChatRowsExpectation: Equatable {
    /// The transcript hasn't been read yet, so whether rows come is unknown.
    case waitingForTranscript
    case showsRows
    case noRows
}

/// The facts readiness is decided from, keyed by tab or task ID. Pure, so
/// the rules are testable without views.
///
/// Several windows can show one task, and each window's content has its own
/// owner. A question asked for one owner counts only that owner's mount and
/// chat views; one asked for no owner counts any window's.
struct ContentReadinessState: Equatable {
    /// A chat tab as one owner's content shows it. A nil owner is a chat
    /// mounted outside any task's tab content.
    struct ChatKey: Hashable {
        let owner: UUID?
        let tabID: UUID
    }

    /// The task each window's tab content has mounted, by the owner that
    /// mounted it.
    private(set) var mountedContent: [UUID: UUID] = [:]
    /// How many views show each chat tab.
    private(set) var chatMounts: [ChatKey: Int] = [:]
    /// Chat tabs whose surface has mounted every stage, with what the list
    /// is expected to show.
    private(set) var chatSurfaces: [ChatKey: ChatRowsExpectation] = [:]
    /// Chat tabs whose list has placed rows since the surface mounted.
    private(set) var rowsPlaced: Set<ChatKey> = []

    func isTaskMounted(_ taskID: UUID) -> Bool {
        mountedContent.values.contains(taskID)
    }

    func isReady(tabID: UUID, taskID: UUID, kind: ContentReadinessKind, owner: UUID? = nil) -> Bool {
        if let owner {
            guard mountedContent[owner] == taskID else { return false }
        } else {
            guard isTaskMounted(taskID) else { return false }
        }
        switch kind {
        case .mounted:
            return true
        case .chat:
            if let owner { return isChatReady(ChatKey(owner: owner, tabID: tabID)) }
            return chatSurfaces.keys.contains { $0.tabID == tabID && isChatReady($0) }
        }
    }

    private func isChatReady(_ key: ChatKey) -> Bool {
        switch chatSurfaces[key] {
        case nil, .waitingForTranscript: false
        case .noRows: true
        case .showsRows: rowsPlaced.contains(key)
        }
    }

    /// `taskID` nil means `owner` shows no content.
    mutating func setContent(_ taskID: UUID?, mountedBy owner: UUID) {
        mountedContent[owner] = taskID
    }

    mutating func setChatSurface(_ expectation: ChatRowsExpectation?, tabID: UUID, owner: UUID? = nil) {
        chatSurfaces[ChatKey(owner: owner, tabID: tabID)] = expectation
    }

    /// Returns whether this changed anything, so a list placing rows on every
    /// pass costs a set lookup.
    @discardableResult
    mutating func noteRowsPlaced(tabID: UUID, owner: UUID? = nil) -> Bool {
        rowsPlaced.insert(ChatKey(owner: owner, tabID: tabID)).inserted
    }

    mutating func chatMounted(tabID: UUID, owner: UUID? = nil) {
        chatMounts[ChatKey(owner: owner, tabID: tabID), default: 0] += 1
    }

    /// An owner's last view of a chat unmounting forgets its rows, so the
    /// next mount waits for its own.
    mutating func chatUnmounted(tabID: UUID, owner: UUID? = nil) {
        let key = ChatKey(owner: owner, tabID: tabID)
        let remaining = (chatMounts[key] ?? 0) - 1
        chatMounts[key] = remaining > 0 ? remaining : nil
        guard remaining <= 0 else { return }
        chatSurfaces[key] = nil
        rowsPlaced.remove(key)
    }
}

extension EnvironmentValues {
    /// The owner whose tab content holds this view, for `ContentReadiness`.
    @Entry var contentReadinessOwner: UUID?
}

/// Answers when a tab's content is ready to be revealed: mounted, and for a
/// chat, with its first visible rows placed or known to have none.
///
/// A switch transition subscribes with `whenReady`, which calls back once,
/// after the frame that made every named tab ready has committed, or when
/// the timeout passes first. Terminals, devices and other always-mounted
/// tabs are ready as soon as their task's content mounts. Nothing renders
/// from it, so the chat list may report rows from inside layout.
@MainActor
final class ContentReadiness {
    static let shared = ContentReadiness()

    enum Outcome: Equatable {
        case ready
        case timedOut
    }

    /// A tab to wait for, described by what readiness needs to know of it.
    struct Target: Equatable {
        let tabID: UUID
        let taskID: UUID
        let kind: ContentReadinessKind
        /// The window whose content must be ready; nil accepts any window's.
        private(set) var window: ObjectIdentifier?

        init(tabID: UUID, taskID: UUID, kind: ContentReadinessKind) {
            self.tabID = tabID
            self.taskID = taskID
            self.kind = kind
        }

        func scoped(toWindow window: ObjectIdentifier) -> Target {
            var scoped = self
            scoped.window = window
            return scoped
        }

        init?(_ tab: TaskTab) {
            guard let task = tab.task else { return nil }
            self.init(tabID: tab.id, taskID: task.id, kind: Self.kind(of: tab))
        }

        static func kind(of tab: TaskTab) -> ContentReadinessKind {
            tab.kind == .agent && tab.transport == .headless ? .chat : .mounted
        }
    }

    /// Cancelling drops the callback; a subscription that already fired
    /// ignores it.
    final class Subscription {
        fileprivate let id = UUID()
        fileprivate weak var owner: ContentReadiness?

        @MainActor func cancel() { owner?.remove(id) }
    }

    static let defaultTimeout: TimeInterval = 4

    private(set) var state = ContentReadinessState()
    /// The owner of each window's tab content.
    private var windowOwners: [ObjectIdentifier: UUID] = [:]

    private var waiters: [UUID: Waiter] = [:]
    private var isDeliveryScheduled = false

    private struct Waiter {
        let targets: [Target]
        let callback: @MainActor (Outcome) -> Void
    }

    /// A target scoped to a window that has no tab content yet is not ready.
    func isReady(_ target: Target) -> Bool {
        var owner: UUID?
        if let window = target.window {
            guard let windowOwner = windowOwners[window] else { return false }
            owner = windowOwner
        }
        return state.isReady(tabID: target.tabID, taskID: target.taskID, kind: target.kind, owner: owner)
    }

    /// `callback` runs once on the main actor: `.ready` after the frame that
    /// made the last target ready commits, or `.timedOut` after `timeout`.
    /// Targets already ready still wait for the current frame to commit.
    @discardableResult
    func whenReady(
        _ targets: [Target],
        timeout: TimeInterval = ContentReadiness.defaultTimeout,
        _ callback: @escaping @MainActor (Outcome) -> Void
    ) -> Subscription {
        let subscription = Subscription()
        subscription.owner = self
        let id = subscription.id
        waiters[id] = Waiter(targets: targets, callback: callback)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            MainActor.assumeIsolated { self?.fire(id, .timedOut) }
        }
        scheduleDelivery()
        return subscription
    }

    func setContent(_ taskID: UUID?, mountedBy owner: UUID) {
        guard state.mountedContent[owner] != taskID else { return }
        state.setContent(taskID, mountedBy: owner)
        scheduleDelivery()
    }

    /// `window` nil forgets `owner`'s window.
    func setWindow(_ window: ObjectIdentifier?, for owner: UUID) {
        let previous = windowOwners.first { $0.value == owner }?.key
        guard previous != window else { return }
        if let previous { windowOwners[previous] = nil }
        if let window { windowOwners[window] = owner }
        scheduleDelivery()
    }

    func setChatSurface(_ expectation: ChatRowsExpectation, tabID: UUID, owner: UUID?) {
        guard state.chatSurfaces[.init(owner: owner, tabID: tabID)] != expectation else { return }
        state.setChatSurface(expectation, tabID: tabID, owner: owner)
        scheduleDelivery()
    }

    func chatMounted(tabID: UUID, owner: UUID?) {
        state.chatMounted(tabID: tabID, owner: owner)
    }

    func chatUnmounted(tabID: UUID, owner: UUID?) {
        state.chatUnmounted(tabID: tabID, owner: owner)
    }

    func noteRowsPlaced(tabID: UUID, owner: UUID?) {
        guard !state.rowsPlaced.contains(.init(owner: owner, tabID: tabID)) else { return }
        state.noteRowsPlaced(tabID: tabID, owner: owner)
        scheduleDelivery()
    }

    private func remove(_ id: UUID) {
        waiters[id] = nil
    }

    private func fire(_ id: UUID, _ outcome: Outcome) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.callback(outcome)
    }

    /// Checks the waiters once the current frame has committed, so a
    /// callback never runs before the content it waited for is on screen.
    private func scheduleDelivery() {
        guard !waiters.isEmpty, !isDeliveryScheduled else { return }
        isDeliveryScheduled = true
        AfterCommit.perform { [weak self] in
            guard let self else { return }
            self.isDeliveryScheduled = false
            let ready = self.waiters.filter { $0.value.targets.allSatisfy(self.isReady) }.map(\.key)
            for id in ready { self.fire(id, .ready) }
        }
    }
}
