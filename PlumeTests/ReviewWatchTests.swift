import Foundation
import Testing
@testable import Plume

/// A batch of file changes relists the review. The tests send the batches,
/// so no real file event can relist it for them.
@MainActor
@Suite(.hangGuard)
struct ReviewWatchTests {
    @MainActor private final class Watch {
        var send: (@MainActor (DirectoryTreeWatcher.Batch) -> Void)?
    }

    /// Runs `body` on a review with one changed file, `a.txt`, once the
    /// listings that opening it starts are over.
    private func withReview(
        _ body: (_ model: ReviewModel, _ root: String, _ send: @MainActor (DirectoryTreeWatcher.Batch) -> Void) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plume-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = RepositoryWatchScope.realPath(folder.path)
        for arguments in [
            ["init", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"],
            ["config", "commit.gpgsign", "false"],
        ] {
            try GitRunner.run(arguments, in: root)
        }
        try write("one\n", to: "a.txt", in: root)
        try GitRunner.run(["add", "."], in: root)
        try GitRunner.run(["commit", "-m", "base"], in: root)
        try write("one\ntwo\n", to: "a.txt", in: root)

        let watch = Watch()
        let model = ReviewModel(directory: root)
        model.makeWatcher = { _, onChange in
            watch.send = onChange
            return DirectoryTreeWatcher(paths: [], onChange: { _ in })
        }
        model.retain()
        defer { model.release() }
        await waitForObservedCondition {
            // Every listing ends by writing its duration.
            _ = model.lastListDuration
            return watch.send != nil && !model.isListing
        }
        try #require(model.files.map(\.path) == ["a.txt"])
        try await body(model, root, try #require(watch.send))
    }

    private func write(_ text: String, to path: String, in root: String) throws {
        try text.write(toFile: "\(root)/\(path)", atomically: true, encoding: .utf8)
    }

    @Test func anEditedFileRelists() async throws {
        try await withReview { model, root, send in
            try write("one\ntwo\nthree\n", to: "a.txt", in: root)
            send(.init(paths: ["\(root)/a.txt"], mustRescan: false))
            try #require(model.isListing)
            await waitForObservedCondition { model.files.first?.addedLines == 2 }
            #expect(model.files.map(\.path) == ["a.txt"])
        }
    }

    @Test func aNewFileRelists() async throws {
        try await withReview { model, root, send in
            try write("new\n", to: "b.txt", in: root)
            send(.init(paths: ["\(root)/b.txt"], mustRescan: false))
            await waitForObservedCondition { model.files.count == 2 }
            #expect(model.files.map(\.path) == ["a.txt", "b.txt"])
        }
    }

    @Test func droppedEventsRelistWhateverTheBatchNames() async throws {
        try await withReview { model, root, send in
            try write("new\n", to: "b.txt", in: root)
            send(.init(paths: [], mustRescan: true))
            try #require(model.isListing)
            await waitForObservedCondition { model.files.count == 2 }
            #expect(model.files.map(\.path) == ["a.txt", "b.txt"])
        }
    }
}
