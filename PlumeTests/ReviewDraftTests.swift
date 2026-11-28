import AppKit
import Foundation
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
        try await Task.sleep(for: .milliseconds(50))
        let after = host.sizeThatFits(in: bounds).height
        #expect(after > before, "\(before) → \(after)")
    }

    @Test func aDraftNeverSavedIsNotWrittenToDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "review-drafts-\(UUID())")
        let store = ReviewDraftStore(directory: directory, writeDelay: .zero)
        let key = "unsaved"
        let model = ReviewModel(source: .workingTree("/tmp"), key: key, draftStore: store)
        let unsaved = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("typed, not saved", for: unsaved)
        try await Task.sleep(for: .milliseconds(100))
        await store.flush()
        #expect(await store.load(key: key).isEmpty)

        let saved = try #require(model.addComment(path: "a.txt", lines: [line]))
        model.setEditingText("saved", for: saved)
        model.saveEditing(saved)
        try await Task.sleep(for: .milliseconds(100))
        await store.flush()
        #expect(await store.load(key: key).map(\.body) == ["saved"])
    }

    @Test func flushNowWritesAPendingSaveBeforeItsDelay() async {
        let directory = FileManager.default.temporaryDirectory.appending(path: "review-drafts-\(UUID())")
        let store = ReviewDraftStore(directory: directory, writeDelay: .seconds(60))
        let comment = ReviewComment(path: "a.txt", side: .new, lines: 1...1, quote: ["one"], body: "kept")
        store.save([comment], key: "quit")
        store.flushNow()
        #expect(FileManager.default.fileExists(atPath: store.file(forKey: "quit").path))
        #expect(await store.load(key: "quit") == [comment])
    }
}
