import AppKit
import Foundation
import os
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct ReviewDraftTests {
    private let line = DiffLine(kind: .added, text: "one", oldNumber: nil, newNumber: 1)

    @Test func aSavedDraftsCardShowsItsBodyInTheSameView() async throws {
        let model = ReviewModel(source: .workingTree("/tmp"), key: "card-\(UUID())", draftStore: nil)
        let id = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("short", for: id)
        model.saveEditing(id)
        let bounds = CGSize(width: 400, height: 4000)
        let host = NSHostingController(rootView: ReviewCommentEditor(model: model, id: id).frame(width: 400))
        let before = host.sizeThatFits(in: bounds).height

        model.updateComment(id, body: Array(repeating: "A long saved body.", count: 20).joined(separator: "\n"))
        var after = before
        for _ in 0..<500 where after <= before {
            try await Task.sleep(for: .milliseconds(5))
            after = host.sizeThatFits(in: bounds).height
        }
        #expect(after > before, "\(before) → \(after)")
    }

    @Test func aDraftNeverSavedIsNotWrittenToDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "review-drafts-\(UUID())")
        let store = ReviewDraftStore(directory: directory, writeDelay: .zero)
        let key = "unsaved"
        let model = ReviewModel(source: .workingTree("/tmp"), key: key, draftStore: store)
        let unsaved = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("typed, not saved", for: unsaved)
        // Landing the drafts schedules the last save, which the flush waits for.
        await model.drafts.loaded()
        await store.flush()
        #expect(await store.load(key: key).isEmpty)

        let saved = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("saved", for: saved)
        model.saveEditing(saved)
        await store.flush()
        #expect(await store.load(key: key).map(\.body) == ["saved"])
    }

    private func queuedBatch(in model: ReviewModel) throws -> (batch: ReviewModel.SentBatch, sent: UUID, later: UUID) {
        let sent = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("sent", for: sent)
        model.saveEditing(sent)
        let blocks: [UserContentBlock] = [.text(ReviewCommentBatch.message(model.writtenComments))]
        let batch = ReviewModel.SentBatch(tabID: UUID(), queueID: UUID(), blocks: blocks, commentIDs: [sent])
        model.markQueued(batch)
        let later = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("written while queued", for: later)
        model.saveEditing(later)
        return (batch, sent, later)
    }

    @Test func aBatchTakenOffTheQueueKeepsEveryDraft() throws {
        let model = ReviewModel(source: .workingTree("/tmp"), key: "withdrawn-\(UUID())", draftStore: nil)
        let (batch, sent, later) = try queuedBatch(in: model)
        let state = ReviewCommentDelivery.state(of: batch, queued: [], withdrawn: [batch.blocks])
        #expect(state == .notDelivered)

        model.settleQueuedBatch(delivered: state == .delivered)
        #expect(model.queuedBatch == nil)
        #expect(model.comments.map(\.id) == [sent, later])
    }

    @Test func aDeliveredBatchRemovesOnlyItsOwnDrafts() throws {
        let model = ReviewModel(source: .workingTree("/tmp"), key: "delivered-\(UUID())", draftStore: nil)
        let (batch, _, later) = try queuedBatch(in: model)
        let merged: [UserContentBlock] = [.text("first"), .text(batch.blocks.plainText)]
        #expect(ReviewCommentDelivery.state(of: batch, queued: [merged], withdrawn: []) == .queued)
        let state = ReviewCommentDelivery.state(of: batch, queued: [], withdrawn: [[.text("something else")]])
        #expect(state == .delivered)

        model.settleQueuedBatch(delivered: state == .delivered)
        #expect(model.queuedBatch == nil)
        #expect(model.comments.map(\.id) == [later])
    }

    @Test func aRequeuedBatchIgnoresAnEarlierWithdrawal() throws {
        let model = ReviewModel(source: .workingTree("/tmp"), key: "requeued-\(UUID())", draftStore: nil)
        let (first, sent, _) = try queuedBatch(in: model)
        let withdrawn = [first.blocks]
        var again = first
        again.withdrawnBefore = withdrawn.count
        #expect(ReviewCommentDelivery.state(of: first, queued: [], withdrawn: withdrawn) == .notDelivered)
        #expect(ReviewCommentDelivery.state(of: again, queued: [], withdrawn: withdrawn) == .delivered)
        #expect(again.commentIDs == [sent])
    }

    @Test func aMergedBatchCannotBeCancelled() throws {
        let model = ReviewModel(source: .workingTree("/tmp"), key: "merged-\(UUID())", draftStore: nil)
        let (batch, _, _) = try queuedBatch(in: model)
        let merged: [UserContentBlock] = [.text("first"), .text(batch.blocks.plainText)]
        #expect(ReviewCommentDelivery.queuedIndex(of: batch, queued: [merged]) == nil)
        #expect(ReviewCommentDelivery.queuedIndex(of: batch, queued: [[.text("x")], batch.blocks.normalized]) == 1)
    }

    @Test func flushNowWritesAPendingSaveBeforeItsDelay() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: "review-drafts-\(UUID())")
        let store = ReviewDraftStore(directory: directory, writeDelay: .neverInATest)
        let comment = ReviewComment(path: "a.txt", side: .new, lines: 1...1, quote: ["one"], body: "kept")
        store.save([comment], key: "quit")
        store.flushNow()
        #expect(FileManager.default.fileExists(atPath: store.file(forKey: "quit").path))
        #expect(await store.load(key: "quit") == [comment])
    }

    /// The first save is past its delay when the second one comes, too late
    /// to cancel, and reaches the disk last.
    @Test(.hangGuard, arguments: [true, false])
    func aSaveHeldUpNeverReplacesALaterOne(quitting: Bool) async {
        let directory = FileManager.default.temporaryDirectory.appending(path: "review-drafts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        let (held, holding) = AsyncStream<Void>.makeStream()
        let (released, releasing) = AsyncStream<Void>.makeStream()
        let store = ReviewDraftStore(directory: directory, writeDelay: .zero) {
            guard isFirst.withLock({ first in
                defer { first = false }
                return first
            }) else { return }
            holding.finish()
            // The later save cancels this task, which must not end the hold.
            await Task.detached { for await _ in released {} }.value
        }
        let old = ReviewComment(path: "a.txt", side: .new, lines: 1...1, quote: ["one"], body: "old")
        var new = old
        new.body = "new"

        let first = store.save([old], key: "a")
        for await _ in held {}
        let second = store.save([new], key: "a")
        if quitting { store.flushNow() } else { await second.value }
        releasing.finish()
        await first.value

        #expect(await store.load(key: "a") == [new])
    }
}
