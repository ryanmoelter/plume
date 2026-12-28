import Foundation
import Testing
@testable import Plume

/// Sending a review's comments clears only those the agent took. A comment
/// that waits, or that no session could hold, stays in the review.
@MainActor
struct ReviewCommentDeliveryTests {
    private static let missingCLI = ClaudePreflight(isTrusted: { _ in true }, isCLIAvailable: { false })

    @MainActor private struct Fixture {
        let task: WorkTask
        let tab: TaskTab
        let session: HeadlessSession
        let model = ReviewModel(source: .workingTree("/tmp"), key: "delivery-\(UUID())", draftStore: nil)

        var commentIDs: [UUID] { model.comments.map(\.id) }

        /// The session the tab has now, which a relaunch replaces.
        var liveSession: HeadlessSession? {
            AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
        }

        @discardableResult
        func write(_ body: String) throws -> UUID {
            let line = DiffLine(kind: .added, text: "one", oldNumber: nil, newNumber: 1)
            let id = try #require(model.addComment(path: "a.txt", lines: [line]))
            model.setEditingText(body, for: id)
            model.saveEditing(id)
            return id
        }
    }

    /// A task whose agent runs with no process behind it.
    private func withAgent(_ body: (Fixture) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "review-delivery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let task = WorkTask(title: "T", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.workingDirectoryPath = folder.path
        let session = HeadlessSession(
            tabID: tab.id, taskID: task.id, statusEngine: StatusEngine(backgroundTasks: BackgroundTaskTracker())
        )
        session.queuedMessageDelivery = { .endOfTurn }
        session.debugLineSink = { _ in }
        AgentSessionManager.shared.debugHold(session)
        defer {
            AgentSessionManager.shared.closeSession(for: tab.id)
            UntrustedDirectoryStore.shared.clear(tabID: tab.id)
            PendingFirstMessageStore.shared.forget(tabID: tab.id)
            DraftStore.shared.setDraft("", forTab: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            try? FileManager.default.removeItem(at: folder)
        }
        try body(Fixture(task: task, tab: tab, session: session))
    }

    @Test func anIdleAgentTakesTheCommentsAndTheReviewClearsThem() throws {
        try withAgent { (fixture) throws in
            var sent: [String] = []
            fixture.session.debugLineSink = { sent.append($0) }
            try fixture.write("Rename this")
            let stale = try fixture.write("Lost its place")
            fixture.model.drafts.applyPlacement(fixture.model.comments.map { comment in
                var comment = comment
                comment.isStale = comment.id == stale
                return comment
            })

            ReviewCommentDelivery.send(fixture.model, in: fixture.task)

            #expect(sent.contains { $0.contains("Rename this") })
            #expect(!sent.contains { $0.contains("Lost its place") })
            #expect(fixture.commentIDs == [stale])
            #expect(fixture.model.queuedBatch == nil)
        }
    }

    @Test func aBusyAgentQueuesTheCommentsAndTheReviewKeepsThem() throws {
        try withAgent { (fixture) throws in
            fixture.session.submit(text: "Working on it")
            #expect(fixture.session.isWorking)
            let comment = try fixture.write("Rename this")

            ReviewCommentDelivery.send(fixture.model, in: fixture.task)

            #expect(fixture.commentIDs == [comment])
            let batch = try #require(fixture.model.queuedBatch)
            #expect(batch.tabID == fixture.tab.id)
            #expect(batch.commentIDs == [comment])
            #expect(fixture.session.queuedMessages == [batch.blocks.normalized])
            #expect(ReviewCommentDelivery.state(of: batch, in: fixture.task) == .queued)
        }
    }

    @Test func anExitedAgentThatCannotRelaunchLeavesTheCommentsUnsent() throws {
        try withAgent { (fixture) throws in
            fixture.session.debugExit(status: 1, errorLine: "boom")
            // With no folder, a relaunch makes no session.
            fixture.tab.workingDirectoryPath = nil
            let comment = try fixture.write("Rename this")

            ReviewCommentDelivery.send(fixture.model, in: fixture.task, preflight: Self.missingCLI)

            #expect(fixture.liveSession == nil)
            #expect(fixture.commentIDs == [comment])
            #expect(fixture.model.queuedBatch == nil)
        }
    }

    @Test func aRelaunchThatCannotStartHoldsTheCommentsInItsQueue() throws {
        try withAgent { (fixture) throws in
            fixture.session.debugExit(status: 1, errorLine: "boom")
            let comment = try fixture.write("Rename this")

            ReviewCommentDelivery.send(fixture.model, in: fixture.task, preflight: Self.missingCLI)

            let relaunched = try #require(fixture.liveSession)
            #expect(relaunched !== fixture.session)
            #expect(relaunched.hasExited)
            let batch = try #require(fixture.model.queuedBatch)
            #expect(relaunched.queuedMessages == [batch.blocks.normalized])
            #expect(fixture.commentIDs == [comment])
        }
    }

    @Test func cancelTakesOnlyTheBatchOffTheQueueAndKeepsTheComments() throws {
        try withAgent { (fixture) throws in
            fixture.session.submit(text: "Working on it")
            fixture.session.submit(text: "Before")
            let comment = try fixture.write("Rename this")
            ReviewCommentDelivery.send(fixture.model, in: fixture.task)
            fixture.session.submit(text: "After")
            let batch = try #require(fixture.model.queuedBatch)

            ReviewCommentDelivery.cancel(fixture.model, in: fixture.task)

            #expect(fixture.session.queuedMessages.map(\.plainText) == ["Before", "After"])
            #expect(fixture.model.queuedBatch == nil)
            #expect(fixture.commentIDs == [comment])
            #expect(ReviewCommentDelivery.state(of: batch, in: fixture.task) == .notDelivered)
        }
    }
}
