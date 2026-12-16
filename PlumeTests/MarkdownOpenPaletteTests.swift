import Foundation
import SwiftData
import Testing

@testable import Plume

/// The open palette lists only markdown files, ranks them fuzzily, keeps the
/// create row last, resolves a typed name to a path inside the project, and
/// creating one writes the file and opens it as a tab.
@MainActor
struct MarkdownOpenPaletteTests {
    private func entry(_ path: String, folder: Bool = false) -> MentionCandidate.FileEntry {
        .init(path: path, isDirectory: folder)
    }

    private func temporaryRoot() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "MarkdownOpenPaletteTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    // MARK: Creating

    @Test func aNameWithoutAMarkdownExtensionGetsMd() throws {
        #expect(try MarkdownNewFilePath.resolve("notes").get() == "notes.md")
        #expect(try MarkdownNewFilePath.resolve("notes.txt").get() == "notes.txt.md")
        #expect(try MarkdownNewFilePath.resolve("README.markdown").get() == "README.markdown")
        #expect(try MarkdownNewFilePath.resolve("  plan.MD ").get() == "plan.MD")
    }

    @Test func aSlashMakesNestedFolders() throws {
        #expect(try MarkdownNewFilePath.resolve("docs/design/plan").get() == "docs/design/plan.md")
        #expect(try MarkdownNewFilePath.resolve("./docs//plan.md").get() == "docs/plan.md")
    }

    @Test func pathsOutsideTheProjectAreRefused() {
        #expect(MarkdownNewFilePath.resolve("../escape") == .failure(.leavesProject))
        #expect(MarkdownNewFilePath.resolve("docs/../../escape.md") == .failure(.leavesProject))
        #expect(MarkdownNewFilePath.resolve("/etc/notes.md") == .failure(.absolute))
        #expect(MarkdownNewFilePath.resolve("~/notes.md") == .failure(.absolute))
        #expect(MarkdownNewFilePath.resolve("docs/") == .failure(.noName))
        #expect(MarkdownNewFilePath.resolve("a:b") == .failure(.invalidCharacter))
    }

    @Test func anExistingFileIsNotOfferedForCreation() {
        let rows = MarkdownOpenSearch.rows(results: ["docs/Plan.md"], query: "docs/plan", existing: ["docs/Plan.md"])
        #expect(rows == [.file("docs/Plan.md")])
    }

    @Test func aRefusedNameShowsWhyInPlaceOfTheCreateRow() {
        let rows = MarkdownOpenSearch.rows(results: [], query: "../x", existing: [])
        #expect(rows == [.cannotCreate(.leavesProject)])
    }

    // MARK: Listing and ranking

    @Test func onlyMarkdownFilesAreListed() {
        let entries = [
            entry("docs", folder: true), entry("docs/a.md"), entry("b.markdown"), entry("c.mdown"), entry("d.mkd"),
            entry("e.txt"), entry("f.swift"), entry("folder.md", folder: true),
        ]
        #expect(MarkdownOpenSearch.markdownFiles(in: entries).map(\.path) == ["docs/a.md", "b.markdown", "c.mdown", "d.mkd"])
    }

    @Test func resultsComeFirstAndTheCreateRowLast() {
        let rows = MarkdownOpenSearch.rows(results: ["showcase.md", "docs/show.md"], query: "sho", existing: [])
        #expect(rows == [.file("showcase.md"), .file("docs/show.md"), .create("sho.md")])
    }

    @Test func withNoQueryThereIsNoCreateRow() {
        #expect(MarkdownOpenSearch.rows(results: ["a.md"], query: " ", existing: []) == [.file("a.md")])
    }

    @Test func aScatteredQueryMatchesFuzzily() {
        let files = ["docs/showcase.md", "notes.md"].map { FileMentionMatcher.Prepared(entry($0)) }
        #expect(MarkdownOpenSearch.matches("shcs", in: files) == ["docs/showcase.md"])
    }

    @Test func matchedCharactersOfTheNameAreHighlighted() {
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "Showcase.md", for: "shcs") == [0, 1, 4, 6])
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "notes.md", for: "docs/no") == [0, 1])
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "notes.md", for: "xyz").isEmpty)
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "release-notes.md", for: "rlnot") == [0, 2, 8, 9, 10])
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "onboarding.md", for: "on") == [0, 1])
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "architecture.md", for: "docs").isEmpty)
        #expect(MarkdownOpenSearch.highlightedOffsets(in: "release-notes.md", for: "on").isEmpty)
    }

    @Test func anEmptyQueryListsTheMostRecentlyModifiedFirst() throws {
        let root = try temporaryRoot()
        for (name, age) in [("old.md", 300.0), ("new.md", 0), ("mid.md", 100)] {
            let path = (root as NSString).appendingPathComponent(name)
            FileManager.default.createFile(atPath: path, contents: Data())
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: path)
        }
        let ordered = MarkdownOpenSearch.byRecency([entry("old.md"), entry("mid.md"), entry("new.md")], root: root)
        #expect(ordered.map(\.path) == ["new.md", "mid.md", "old.md"])
    }

    // MARK: The model

    @Test func theModelListsAndNarrowsWithTheCreateRowLast() async throws {
        let root = try temporaryRoot()
        let listing: [MentionCandidate.FileEntry] = [
            .init(path: "showcase.md", isDirectory: false), .init(path: "main.swift", isDirectory: false),
        ]
        let model = MarkdownOpenPaletteModel(
            directory: root, debounce: .zero, listEntries: { _ in listing }, refreshedEntries: { _ in listing })
        model.start()
        await model.settle()
        #expect(model.rows == [.file("showcase.md")])

        model.query = "show"
        await model.settle()
        #expect(model.rows == [.file("showcase.md"), .create("show.md")])
        #expect(model.selectedRow == .file("showcase.md"))

        model.query = "zzz"
        await model.settle()
        #expect(model.rows == [.create("zzz.md")])
        #expect(model.selectedRow == .create("zzz.md"))
    }

    @Test func aFileTheRefreshedListingAddsShowsUp() async throws {
        let root = try temporaryRoot()
        let model = MarkdownOpenPaletteModel(
            directory: root,
            debounce: .zero,
            listEntries: { _ in [] },
            refreshedEntries: { _ in [.init(path: "new.md", isDirectory: false)] }
        )
        model.start()
        for _ in 0..<200 where model.rows != [.file("new.md")] {
            try await Task.sleep(for: .milliseconds(10))
            await model.settle()
        }
        #expect(model.rows == [.file("new.md")])
    }

    @Test func creatingWritesTheFileAndOpensItAsATab() async throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let root = try temporaryRoot()
        let model = MarkdownOpenPaletteModel(
            directory: root, debounce: .zero, listEntries: { _ in [] }, refreshedEntries: { _ in [] })
        model.start()
        model.query = "notes/today"
        await model.settle()
        #expect(model.selectedRow == .create("notes/today.md"))

        let row = try #require(model.selectedRow)
        let path = try #require(try await model.path(for: row))
        let tab = TaskStore.openMarkdownTab(path: path, in: task, context: context)

        let expected = URL(fileURLWithPath: root).appending(path: "notes/today.md").standardizedFileURL.path
        #expect(path == expected)
        #expect(MarkdownFileKind.isRegularFile(path: expected))
        #expect(try Data(contentsOf: URL(fileURLWithPath: expected)).isEmpty)
        #expect(tab.markdownPath == (expected as NSString).standardizingPath)
        #expect(task.selectedTabID == tab.id)
    }

    @Test func creatingOverAnExistingFileKeepsItsText() throws {
        let root = try temporaryRoot()
        let path = (root as NSString).appendingPathComponent("kept.md")
        try Data("# Kept\n".utf8).write(to: URL(fileURLWithPath: path))
        #expect(try MarkdownNewFilePath.create("kept.md", in: root) == URL(fileURLWithPath: path).standardizedFileURL.path)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "# Kept\n")
    }
}
