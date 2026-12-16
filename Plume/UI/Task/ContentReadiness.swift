import Foundation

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
/// Several windows can show one task, so a task stays mounted while any
/// window's content holds it, and a chat stays mounted while any of its
/// views does.
struct ContentReadinessState: Equatable {
    /// The task each window's tab content has mounted, by the owner that
    /// mounted it.
    private(set) var mountedContent: [UUID: UUID] = [:]
    /// How many views show each chat tab.
    private(set) var chatMounts: [UUID: Int] = [:]
    /// Chat tabs whose surface has mounted every stage, with what the list
    /// is expected to show.
    private(set) var chatSurfaces: [UUID: ChatRowsExpectation] = [:]
    /// Chat tabs whose list has placed rows since the surface mounted.
    private(set) var rowsPlaced: Set<UUID> = []

    func isTaskMounted(_ taskID: UUID) -> Bool {
        mountedContent.values.contains(taskID)
    }

    func isReady(tabID: UUID, taskID: UUID, kind: ContentReadinessKind) -> Bool {
        guard isTaskMounted(taskID) else { return false }
        switch kind {
        case .mounted:
            return true
        case .chat:
            switch chatSurfaces[tabID] {
            case nil, .waitingForTranscript: return false
            case .noRows: return true
            case .showsRows: return rowsPlaced.contains(tabID)
            }
        }
    }

    /// `taskID` nil means `owner` shows no content.
    mutating func setContent(_ taskID: UUID?, mountedBy owner: UUID) {
        mountedContent[owner] = taskID
    }

    mutating func setChatSurface(_ expectation: ChatRowsExpectation?, tabID: UUID) {
        chatSurfaces[tabID] = expectation
    }

    /// Returns whether this changed anything, so a list placing rows on every
    /// pass costs a set lookup.
    @discardableResult
    mutating func noteRowsPlaced(tabID: UUID) -> Bool {
        rowsPlaced.insert(tabID).inserted
    }

    mutating func chatMounted(tabID: UUID) {
        chatMounts[tabID, default: 0] += 1
    }

    /// The last view of a chat unmounting forgets its rows, so the next
    /// mount waits for its own.
    mutating func chatUnmounted(tabID: UUID) {
        let remaining = (chatMounts[tabID] ?? 0) - 1
        chatMounts[tabID] = remaining > 0 ? remaining : nil
        guard remaining <= 0 else { return }
        chatSurfaces[tabID] = nil
        rowsPlaced.remove(tabID)
    }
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

        init(tabID: UUID, taskID: UUID, kind: ContentReadinessKind) {
            self.tabID = tabID
            self.taskID = taskID
            self.kind = kind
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

    static let defaultTimeout: TimeInterval = 1.5

    private(set) var state = ContentReadinessState()

    private var waiters: [UUID: Waiter] = [:]
    private var isDeliveryScheduled = false

    private struct Waiter {
        let targets: [Target]
        let callback: @MainActor (Outcome) -> Void
    }

    func isReady(_ target: Target) -> Bool {
        state.isReady(tabID: target.tabID, taskID: target.taskID, kind: target.kind)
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

    func setChatSurface(_ expectation: ChatRowsExpectation, tabID: UUID) {
        guard state.chatSurfaces[tabID] != expectation else { return }
        state.setChatSurface(expectation, tabID: tabID)
        scheduleDelivery()
    }

    func chatMounted(tabID: UUID) {
        state.chatMounted(tabID: tabID)
    }

    func chatUnmounted(tabID: UUID) {
        state.chatUnmounted(tabID: tabID)
    }

    func noteRowsPlaced(tabID: UUID) {
        guard !state.rowsPlaced.contains(tabID) else { return }
        state.noteRowsPlaced(tabID: tabID)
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
