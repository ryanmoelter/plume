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

    @Test(arguments: ["shot.png", "shots/Demo.MOV", "../icon.svg", "/tmp/a.gif"])
    func anImageOrVideoNameOffersNoCreateRow(query: String) {
        #expect(MarkdownOpenSearch.rows(results: [], query: query, existing: []).isEmpty)
        #expect(MarkdownOpenSearch.rows(results: ["shot.png.md"], query: query, existing: []) == [.file("shot.png.md")])
    }

    // MARK: Listing and ranking

    @Test func onlyFilesATabOpensAreListed() {
        let entries = [
            entry("docs", folder: true), entry("docs/a.md"), entry("b.markdown"), entry("c.mdown"), entry("d.mkd"),
            entry("e.txt"), entry("f.swift"), entry("folder.md", folder: true), entry("shots/g.PNG"), entry("h.mov"), entry("i.webm"),
        ]
        #expect(MarkdownOpenSearch.openableFiles(in: entries).map(\.path)
            == ["docs/a.md", "b.markdown", "c.mdown", "d.mkd", "shots/g.PNG", "h.mov"])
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

    /// Only the images are past the limit, so only they lose their dates.
    @Test func aKindWithTooManyFilesIsListedLastByPath() throws {
        let root = try temporaryRoot()
        for (name, age) in [("old.md", 300.0), ("new.md", 0), ("mid.mov", 100)] {
            let path = (root as NSString).appendingPathComponent(name)
            FileManager.default.createFile(atPath: path, contents: Data())
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: path)
        }
        let files = ["1.png", "2.png", "3.png", "mid.mov", "new.md", "old.md"].map { entry($0) }
        let ordered = MarkdownOpenSearch.byRecency(files, root: root, statLimit: 2)
        #expect(ordered.map(\.path) == ["new.md", "mid.mov", "old.md", "1.png", "2.png", "3.png"])
    }

    @Test func aTypedMediaPathOnDiskIsFoundThoughUnlisted() throws {
        let root = try temporaryRoot()
        let folder = URL(fileURLWithPath: root).appending(path: "build")
        try FileManager.default.createDirectory(at: folder.appending(path: "folder.png"), withIntermediateDirectories: true)
        for name in ["shot.png", "notes.md"] { try Data().write(to: folder.appending(path: name)) }
        func found(_ query: String, listed: Set<String> = []) -> String? {
            MarkdownOpenSearch.unlistedMedia(query, listed: listed, root: root)
        }
        #expect(found(" build/shot.png ") == "build/shot.png")
        #expect(found("./build//shot.png") == "build/shot.png")
        #expect(found("build/shot.png", listed: ["Build/shot.png"]) == nil)
        for query in ["build/missing.png", "build/folder.png", "build/notes.md", "build/shot", "\(root)/build/shot.png", "x/../build/shot.png"] {
            #expect(found(query) == nil, "\(query)")
        }
    }

    // MARK: The model

    @Test func theModelOpensATypedMediaPathGitIgnores() async throws {
        let root = try temporaryRoot()
        let folder = URL(fileURLWithPath: root).appending(path: "build")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: "shot.png"))
        let model = MarkdownOpenPaletteModel(directory: root, debounce: .zero, listEntries: { _ in [] }, refreshedEntries: { _ in [] })
        model.query = "build/shot.png"
        await model.settle()
        #expect(model.rows == [.file("build/shot.png")])
        let path = try #require(try await model.path(for: .file("build/shot.png")))
        #expect(FileTabContent.isRegularFile(path: path))
    }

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

    @Test func aRefreshKeepsTheSelectedRow() async throws {
        let root = try temporaryRoot()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let model = MarkdownOpenPaletteModel(
            directory: root,
            debounce: .zero,
            listEntries: { _ in ["a.md", "b.md", "c.md"].map { .init(path: $0, isDirectory: false) } },
            refreshedEntries: { _ in
                for await _ in gate { break }
                return ["0.md", "a.md", "b.md", "c.md"].map { .init(path: $0, isDirectory: false) }
            }
        )
        model.start()
        await model.settle()
        model.moveSelection(by: 2)
        #expect(model.selectedRow == .file("c.md"))

        release.yield()
        for _ in 0..<200 where model.rows.count != 4 {
            try await Task.sleep(for: .milliseconds(10))
            await model.settle()
        }
        #expect(model.rows.first == .file("0.md"))
        #expect(model.selectedRow == .file("c.md"))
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
        let tab = TaskStore.openFileTab(path: path, in: task, context: context)

        let expected = URL(fileURLWithPath: root).appending(path: "notes/today.md").standardizedFileURL.path
        #expect(path == expected)
        #expect(FileTabContent.isRegularFile(path: expected))
        #expect(try Data(contentsOf: URL(fileURLWithPath: expected)).isEmpty)
        #expect(tab.markdownPath == (expected as NSString).standardizingPath)
        #expect(task.selectedTabID == tab.id)
    }

    // MARK: Scope

    @Test func aLeadingRunOfParentSegmentsClimbsOneLevelEach() {
        let home = "/Users/me"
        let start = "/Users/me/dev/project/docs"
        let none = MarkdownOpenScope(query: "notes", directory: start, homeDirectory: home)
        #expect((none.root, none.text, none.prefix) == (start, "notes", ""))

        let one = MarkdownOpenScope(query: "../", directory: start, homeDirectory: home)
        #expect((one.root, one.text, one.prefix) == ("/Users/me/dev/project", "", "../"))

        let two = MarkdownOpenScope(query: "../../notes", directory: start, homeDirectory: home)
        #expect((two.root, two.text, two.prefix) == ("/Users/me/dev", "notes", "../../"))
    }

    @Test func aParentSegmentPastTheStartChangesNothing() {
        let scope = MarkdownOpenScope(query: "docs/../x", directory: "/Users/me/dev", homeDirectory: "/Users/me")
        #expect((scope.root, scope.text, scope.prefix) == ("/Users/me/dev", "docs/../x", ""))
        #expect(MarkdownNewFilePath.resolve(scope.text) == .failure(.leavesProject))
        #expect(MarkdownOpenScope(query: "..", directory: "/Users/me/dev", homeDirectory: "/Users/me").root == "/Users/me/dev")
    }

    @Test func climbingStopsAtHomeInsideItAndAtTheRootOutsideIt() {
        let inside = MarkdownOpenScope(query: "../../../../x", directory: "/Users/me/dev", homeDirectory: "/Users/me")
        #expect((inside.root, inside.text, inside.prefix) == ("/Users/me", "x", "../"))

        let outside = MarkdownOpenScope(query: "../../../x", directory: "/tmp/a", homeDirectory: "/Users/me")
        #expect((outside.root, outside.text, outside.prefix) == ("/", "x", "../../"))
    }

    @Test func theModelSearchesAndCreatesInTheParentFolder() async throws {
        let parent = try temporaryRoot()
        let directory = (parent as NSString).appendingPathComponent("tab")
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let listings: [String: [MentionCandidate.FileEntry]] = [
            FileMentionIndex.standardizedPath(directory): [.init(path: "inner.md", isDirectory: false)],
            FileMentionIndex.standardizedPath(parent): [.init(path: "tab/inner.md", isDirectory: false), .init(path: "outer.md", isDirectory: false)],
        ]
        let list: @Sendable (String) async -> [MentionCandidate.FileEntry] = { listings[$0] ?? [] }
        let model = MarkdownOpenPaletteModel(
            directory: directory, homeDirectory: "/nonexistent-home", debounce: .zero, listEntries: list, refreshedEntries: list)
        model.start()
        await model.settle()
        #expect(model.rows == [.file("inner.md")])

        model.query = "../outer"
        #expect(model.scope?.root == FileMentionIndex.standardizedPath(parent))
        await model.settle()
        #expect(model.rows == [.file("outer.md")])
        #expect(model.listedRoot == FileMentionIndex.standardizedPath(parent))

        model.query = "../todo"
        await model.settle()
        #expect(model.rows == [.create("../todo.md")])
        let path = try #require(try await model.path(for: .create("../todo.md")))
        #expect(path == URL(fileURLWithPath: parent).appending(path: "todo.md").standardizedFileURL.path)
        #expect(FileTabContent.isRegularFile(path: path))
    }

    @Test func creatingOverAnExistingFileKeepsItsText() throws {
        let root = try temporaryRoot()
        let path = (root as NSString).appendingPathComponent("kept.md")
        try Data("# Kept\n".utf8).write(to: URL(fileURLWithPath: path))
        #expect(try MarkdownNewFilePath.create("kept.md", in: root) == URL(fileURLWithPath: path).standardizedFileURL.path)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "# Kept\n")
    }
}
