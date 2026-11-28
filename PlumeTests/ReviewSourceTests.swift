import Foundation
import SwiftUI
import Testing
@testable import Plume

/// A fixed commit range against a scratch repository, and drafts that
/// survive a new store.
@MainActor
struct ReviewSourceTests {
    private static func makeRepository() throws -> (root: String, base: String, head: String) {
        let root = FileManager.default.temporaryDirectory.appending(path: "plume-source-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        for arguments in [["init", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"], ["config", "commit.gpgsign", "false"]] {
            try GitRunner.run(arguments, in: root)
        }
        let original = (1...60).map { "line \($0)" }
        try (original.joined(separator: "\n") + "\n").write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try GitRunner.run(["add", "."], in: root)
        try GitRunner.run(["commit", "-m", "base"], in: root)
        let base = try GitRunner.run(["rev-parse", "HEAD"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = original
        changed[29] = "line 30 changed"
        try (changed.joined(separator: "\n") + "\n").write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try "new\n".write(toFile: "\(root)/b.txt", atomically: true, encoding: .utf8)
        try GitRunner.run(["add", "."], in: root)
        try GitRunner.run(["commit", "-m", "head"], in: root)
        let head = try GitRunner.run(["rev-parse", "HEAD"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)
        // Uncommitted work a fixed range must not show.
        try "dirty\n".write(toFile: "\(root)/a.txt", atomically: true, encoding: .utf8)
        try "untracked\n".write(toFile: "\(root)/c.txt", atomically: true, encoding: .utf8)
        return (root, base, head)
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func aFixedRangeListsOnlyItsCommitsAndReadsTheNewSideFromHead() async throws {
        let repository = try Self.makeRepository()
        defer { try? FileManager.default.removeItem(atPath: repository.root) }
        let source = ReviewSource(directory: repository.root, range: .commits(base: repository.base, head: repository.head))
        let model = ReviewModel(source: source, key: "fixed", draftStore: nil)
        model.retain()
        defer { model.release() }
        try await Self.waitUntil { model.phase == .loaded }
        #expect(model.files.map(\.path) == ["a.txt", "b.txt"])
        #expect(model.baseOptions == nil)

        model.loadContent(for: "a.txt")
        try await Self.waitUntil {
            if case .loaded = model.contents["a.txt"] { return true }
            return false
        }
        guard case .loaded(.text(let body), _) = model.contents["a.txt"] else {
            Issue.record("expected text")
            return
        }
        #expect(body.newLines == nil)
        #expect(model.newSides["a.txt"] == nil)

        let gap = try #require(DiffContextExpander.gaps(of: body.hunks, newLineCount: 60).compactMap { $0 }.first)
        model.expand("a.txt", gap: gap, .all)
        try await Self.waitUntil { model.expansions["a.txt"]?[gap.index] != nil }
        #expect(model.newSides["a.txt"]?.count == 60)
        #expect(model.newSides["a.txt"]?[29] == "line 30 changed")
        try await Self.waitUntil { model.contextSpans["a.txt"]?.count == gap.count }
    }

    private static func loadedBody(_ model: ReviewModel, _ path: String) async throws -> ReviewTextBody {
        try await waitUntil {
            if case .loaded = model.contents[path] { return true }
            return false
        }
        guard case .loaded(.text(let body), _) = model.contents[path] else { throw CancellationError() }
        return body
    }

    private static func fixedModel(_ repository: (root: String, base: String, head: String)) async throws -> ReviewModel {
        let source = ReviewSource(directory: repository.root, range: .commits(base: repository.base, head: repository.head))
        let model = ReviewModel(source: source, key: "fixed-\(UUID())", draftStore: nil)
        model.retain()
        try await waitUntil { model.phase == .loaded }
        model.loadContent(for: "a.txt")
        return model
    }

    @Test func twoQuickExpandsBothCountWithTheSameStaleGap() async throws {
        let repository = try Self.makeRepository()
        defer { try? FileManager.default.removeItem(atPath: repository.root) }
        let model = try await Self.fixedModel(repository)
        defer { model.release() }
        let body = try await Self.loadedBody(model, "a.txt")
        let gap = try #require(DiffContextExpander.gaps(of: body.hunks, newLineCount: 60).compactMap { $0 }.last)
        #expect(gap.count > ReviewModel.expandStep)

        model.expand("a.txt", gap: gap, .down)
        model.expand("a.txt", gap: gap, .down)
        try await Self.waitUntil { model.expansions["a.txt"]?[gap.index]?.fromTop == min(2 * ReviewModel.expandStep, gap.count) }
        try await Self.waitUntil { model.contextSpans["a.txt"]?.count == min(2 * ReviewModel.expandStep, gap.count) }
        model.expand("a.txt", gap: gap, .down)
        #expect(model.expansions["a.txt"]?[gap.index]?.fromTop == gap.count)
    }

    @Test func expandedContextOutlivesAReleaseAndALiftedCap() async throws {
        let repository = try Self.makeRepository()
        defer { try? FileManager.default.removeItem(atPath: repository.root) }
        let model = try await Self.fixedModel(repository)
        let body = try await Self.loadedBody(model, "a.txt")
        let gap = try #require(DiffContextExpander.gaps(of: body.hunks, newLineCount: 60).compactMap { $0 }.first)
        model.expand("a.txt", gap: gap, .all)
        try await Self.waitUntil { model.contextSpans["a.txt"]?.count == gap.count }

        model.release()
        #expect(model.newSides.isEmpty)
        model.retain()
        defer { model.release() }
        try await Self.waitUntil { model.phase == .loaded }
        model.loadContent(for: "a.txt")
        _ = try await Self.loadedBody(model, "a.txt")
        #expect(model.expansions["a.txt"]?[gap.index] != nil)
        try await Self.waitUntil { model.newSides["a.txt"] != nil }

        model.loadContent(for: "a.txt", liftingCap: true)
        _ = try await Self.loadedBody(model, "a.txt")
        #expect(model.expansions["a.txt"]?[gap.index] != nil)
        #expect(model.contextSpans["a.txt"]?.count == gap.count)
    }

    @Test func aReloadOfTheSameDiffKeepsHighlightsInFlight() async throws {
        let repository = try Self.makeRepository()
        defer { try? FileManager.default.removeItem(atPath: repository.root) }
        let model = try await Self.fixedModel(repository)
        defer { model.release() }
        let body = try await Self.loadedBody(model, "a.txt")
        let gap = try #require(DiffContextExpander.gaps(of: body.hunks, newLineCount: 60).compactMap { $0 }.last)
        model.expand("a.txt", gap: gap, .all)
        try await Self.waitUntil { model.newSides["a.txt"] != nil }
        model.loadContent(for: "a.txt", reloading: true)
        try await Self.waitUntil { model.contextSpans["a.txt"]?.count == gap.count }
        #expect(model.expansions["a.txt"]?[gap.index] != nil)
    }

    @Test func expandingCountsFromContextAThreadAlreadyOpened() async throws {
        let repository = try Self.makeRepository()
        defer { try? FileManager.default.removeItem(atPath: repository.root) }
        let model = try await Self.fixedModel(repository)
        defer { model.release() }
        let body = try await Self.loadedBody(model, "a.txt")
        model.threadContent = { _ in AnyView(EmptyView()) }
        model.setInlineThreads([ReviewInlineThread(id: "t", path: "a.txt", side: .new, line: 10)])
        try await Self.waitUntil { model.newSides["a.txt"] != nil }
        let gap = try #require(DiffContextExpander.gaps(of: body.hunks, newLineCount: 60).compactMap { $0 }.first)
        #expect(gap.new == 1 ..< 27)

        model.expand("a.txt", gap: gap, .down)
        // The thread at line 10 already shows lines 1–13: itself, the lines
        // above it and three below. One step shows the 13 left.
        #expect(model.expansions["a.txt"]?[gap.index]?.fromTop == 26)
    }

    @Test func theStoreHandsOutOneModelPerKeyAndReplacesItForANewSource() {
        let store = ReviewStore()
        let first = store.model(forKey: "pr", source: ReviewSource(directory: "/tmp/x", range: .commits(base: "a", head: "b")))
        #expect(store.model(forKey: "pr", source: ReviewSource(directory: "/tmp/x", range: .commits(base: "a", head: "b"))) === first)
        let moved = store.model(forKey: "pr", source: ReviewSource(directory: "/tmp/x", range: .commits(base: "a", head: "c")))
        #expect(moved !== first)
        #expect(store.model(for: "/tmp/x").source == .workingTree("/tmp/x"))
    }

    @Test func aReplacingModelSharesTheDraftsOfItsKey() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-drafts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let draftStore = ReviewDraftStore(directory: directory, writeDelay: .seconds(60))
        let store = ReviewStore(draftStore: draftStore)
        let first = store.model(forKey: "pr", source: ReviewSource(directory: "/tmp/x", range: .commits(base: "a", head: "b")))
        await first.drafts.loaded()
        let line = DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 3)
        let sent = try #require(first.addComment(path: "a.swift", lines: [line]))
        first.setEditingText("Sent", for: sent)
        first.saveEditing(sent)
        let open = try #require(first.addComment(path: "a.swift", lines: [line]))
        first.setEditingText("Still typing", for: open)

        let second = store.model(forKey: "pr", source: ReviewSource(directory: "/tmp/x", range: .commits(base: "a", head: "c")))
        #expect(second !== first)
        #expect(second.comments.map(\.body) == ["Sent", ""])
        #expect(second.editingTexts[open] == "Still typing")

        first.markDelivered([sent])
        #expect(second.comments.map(\.id) == [open])
        draftStore.flushNow()
        #expect(await draftStore.load(key: "pr").isEmpty)
    }

    @Test func draftsRoundTripThroughANewStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-drafts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let comment = try #require(ReviewComment(
            path: "a.swift",
            lines: [DiffLine(kind: .removed, text: "gone", oldNumber: 4, newNumber: nil)],
            side: .old,
            body: "Why remove this?"
        ))
        let writer = ReviewDraftStore(directory: directory, writeDelay: .zero)
        writer.save([comment], key: "/repo")
        await writer.flush()
        let reader = ReviewDraftStore(directory: directory)
        #expect(await reader.load(key: "/repo") == [comment])
        #expect(await reader.load(key: "/other").isEmpty)

        writer.save([], key: "/repo")
        await writer.flush()
        #expect(!FileManager.default.fileExists(atPath: writer.file(forKey: "/repo").path))
    }

    @Test func aModelLoadsItsDraftsAndSavesWhatTheEditorKeeps() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plume-drafts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReviewDraftStore(directory: directory, writeDelay: .zero)
        let model = ReviewModel(source: .workingTree("/repo"), key: "/repo", draftStore: store)
        let line = DiffLine(kind: .added, text: "x", oldNumber: nil, newNumber: 3)
        let id = try #require(model.addComment(path: "a.swift", lines: [line]))
        #expect(model.isEditing(id))
        model.setEditingText("Looks off", for: id)
        model.saveEditing(id)
        #expect(!model.isEditing(id))
        #expect(model.writtenComments.map(\.body) == ["Looks off"])
        try await Self.waitUntil { FileManager.default.fileExists(atPath: store.file(forKey: "/repo").path) }
        await store.flush()

        let reopened = ReviewModel(source: .workingTree("/repo"), key: "/repo", draftStore: store)
        try await Self.waitUntil { !reopened.comments.isEmpty }
        #expect(reopened.comments.map(\.body) == ["Looks off"])

        let empty = try #require(reopened.addComment(path: "a.swift", lines: [line]))
        reopened.cancelEditing(empty)
        #expect(reopened.comments.count == 1)
    }
}
