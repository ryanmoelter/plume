import AppKit
import Foundation
import SwiftData
import Testing

@testable import Plume

/// A markdown tab is named for its file, opens once per file per task, opens
/// from `plume open` behind the selection unless asked to select it, and
/// guards unsaved changes with alerts whose text names the files.
@MainActor
struct MarkdownTabTests {
    private let context: ModelContext

    init() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
    }

    private func markdownFile() throws -> String {
        let url = FileManager.default.temporaryDirectory.appending(path: "MarkdownTabTests-\(UUID().uuidString).md")
        try Data("# Notes\n".utf8).write(to: url)
        return url.path
    }

    @Test func aTabHasNoFileByDefaultAndIsNamedForItsFile() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.addTab(to: task, kind: .markdown, in: context)
        #expect(tab.markdownPath == nil)
        #expect(tab.displayTitle == "Markdown")
        tab.markdownPath = "/tmp/docs/README.md"
        #expect(tab.displayTitle == "README.md")
    }

    @Test func openingTheSameFileTwiceSelectsTheOneTab() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = TaskStore.openMarkdownTab(path: "/tmp/docs/README.md", in: task, context: context)
        TaskStore.addTab(to: task, kind: .terminal, in: context)

        let second = TaskStore.openMarkdownTab(path: "/tmp/docs/../docs/README.md", in: task, context: context)

        #expect(second.id == first.id)
        #expect(task.tabs.filter { $0.kind == .markdown }.count == 1)
        #expect(task.selectedTabID == first.id)
    }

    @Test func openingAFileThroughASymlinkSelectsTheOneTab() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "MarkdownTabTests-\(UUID().uuidString)")
        let real = directory.appending(path: "real")
        let alias = directory.appending(path: "alias")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("# Notes\n".utf8).write(to: real.appending(path: "notes.md"))
        let viaAlias = alias.appending(path: "notes.md").path
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = TaskStore.openMarkdownTab(path: viaAlias, in: task, context: context)

        let second = TaskStore.openMarkdownTab(path: real.appending(path: "notes.md").path, in: task, context: context)

        #expect(second.id == first.id)
        #expect(first.markdownPath == viaAlias)
    }

    @Test func aNewMarkdownTabLandsAfterTheSelectedTab() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let selected = task.orderedTabs[0]
        let terminal = TaskStore.addTab(to: task, kind: .terminal, selecting: false, in: context)

        let tab = TaskStore.openMarkdownTab(path: "/tmp/a.md", in: task, context: context)

        #expect(task.orderedTabs.map(\.id) == [selected.id, tab.id, terminal.id])
        #expect(task.selectedTabID == tab.id)
    }

    @Test(arguments: [false, true])
    func aNewMarkdownTabLandsPastTheSelectedTabsChildSessions(selectingTheChild: Bool) {
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = task.orderedTabs[0]
        let child = TaskStore.addTab(to: task, kind: .agent, selecting: false, in: context)
        child.parentTabID = parent.id
        let terminal = TaskStore.addTab(to: task, kind: .terminal, selecting: false, in: context)
        TaskStore.selectTab(selectingTheChild ? child : parent, in: task)

        let tab = TaskStore.openMarkdownTab(path: "/tmp/a.md", in: task, context: context)

        #expect(task.orderedTabs.map(\.id) == [parent.id, child.id, tab.id, terminal.id])
    }

    @Test func aPaneOpensItsMarkdownTabThereButAnOpenFileStaysPut() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let left = task.orderedTabs[0]
        let right = TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.splitRight(in: task)
        let trailing = TaskStore.addTab(to: task, kind: .terminal, pane: 1, selecting: false, in: context)
        TaskStore.selectTab(left, in: task)
        #expect(task.panes.map { $0.map(\.id) } == [[left.id], [right.id, trailing.id]])

        let tab = TaskStore.openMarkdownTab(path: "/tmp/a.md", in: task, pane: 1, context: context)

        #expect(task.panes.map { $0.map(\.id) } == [[left.id], [right.id, tab.id, trailing.id]])
        #expect(task.selectedTabID == tab.id)

        TaskStore.selectTab(left, in: task)
        let again = TaskStore.openMarkdownTab(path: "/tmp/a.md", in: task, pane: 0, context: context)
        #expect(again.id == tab.id)
        #expect(again.paneIndex == 1)
        #expect(task.selectedTabID == tab.id)
    }

    // MARK: plume open

    private func makeHandler(task: WorkTask, revealed: @escaping () -> Void = {}) -> CLICommandHandler {
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        handler.directories = TabDirectoryStore()
        handler.registerWindow(UUID(), .init(
            window: { nil },
            task: { id in task.id == id ? task : nil },
            taskIDForTab: { tabID in task.tabs.contains { $0.id == tabID } ? task.id : nil },
            context: context,
            reveal: { _ in revealed() }
        ))
        return handler
    }

    @Test func openingFromTheCommandLineAddsATabBehindTheSelection() async throws {
        let path = try markdownFile()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let selected = task.selectedTabID
        let handler = makeHandler(task: task)

        let response = await handler.handle(.openMarkdown(.init(path: path, tabID: caller.id, select: false)))

        #expect(response.ok)
        #expect(response.created == true)
        let tab = try #require(task.tabs.first { $0.id == response.tabID })
        #expect(tab.kind == .markdown)
        #expect(tab.markdownPath == path)
        #expect(task.selectedTabID == selected)

        let again = await handler.handle(.openMarkdown(.init(path: path, taskID: task.id, select: false)))
        #expect(again.tabID == tab.id)
        #expect(again.created == false)
    }

    @Test func selectingFromTheCommandLineRevealsTheTab() async throws {
        let path = try markdownFile()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let task = TaskStore.createTask(in: context, siblings: [])
        var revealed = false
        let handler = makeHandler(task: task) { revealed = true }

        let response = await handler.handle(.openMarkdown(.init(path: path, taskID: task.id, select: true)))

        #expect(task.selectedTabID == response.tabID)
        #expect(revealed)
    }

    @Test func theCommandLineRefusesOtherFilesAndMissingOnes() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = makeHandler(task: task)
        let text = FileManager.default.temporaryDirectory.appending(path: "MarkdownTabTests-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: text)
        defer { try? FileManager.default.removeItem(at: text) }

        let other = await handler.handle(.openMarkdown(.init(path: text.path, taskID: task.id, select: false)))
        let missing = await handler.handle(.openMarkdown(.init(path: "/nonexistent/\(UUID()).md", taskID: task.id, select: false)))
        let relative = await handler.handle(.openMarkdown(.init(path: "notes.md", taskID: task.id, select: false)))

        #expect(other.error?.contains("not a markdown file") == true)
        #expect(missing.error?.contains("no such file") == true)
        #expect(!relative.ok)
        #expect(task.tabs.allSatisfy { $0.kind != .markdown })
    }

    @Test func theCommandLineRefusesAnArchivedTask() async throws {
        let path = try markdownFile()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        task.isArchived = true
        let handler = makeHandler(task: task)

        let byTask = await handler.handle(.openMarkdown(.init(path: path, taskID: task.id, select: false)))
        let byTab = await handler.handle(.openMarkdown(.init(path: path, tabID: caller.id, select: false)))

        #expect(byTask.error?.contains("is archived") == true)
        #expect(byTab.error?.contains("is archived") == true)
        #expect(task.tabs.allSatisfy { $0.kind != .markdown })
    }

    @Test func deletingATaskFromCodeKeepsOneWithUnsavedMarkdown() async throws {
        let path = try markdownFile()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.openMarkdownTab(path: path, in: task, context: context)
        let handler = makeHandler(task: task)
        let store = MarkdownDocumentStore.shared
        let document = store.document(for: tab.id, path: path)
        defer { store.forget(tabID: tab.id) }
        await document.loaded()
        document.editor.textView.insertText("more ", replacementRange: NSRange(location: 0, length: 0))
        #expect(document.needsSave)

        let taskID = task.id
        func exists() throws -> Bool { try context.fetch(FetchDescriptor<WorkTask>()).contains { $0.id == taskID } }

        handler.deleteTask(taskID)
        #expect(try exists())

        store.forget(tabID: tab.id)
        handler.deleteTask(taskID)
        #expect(try !exists())
    }

    @Test func openParsesItsOptions() throws {
        func parse(_ arguments: [String]) throws -> CLIInvocation {
            try CLICommandLine.parse(arguments, executableName: "plume")
        }
        #expect(try parse(["open", "README.md"]) == .open(path: "README.md", taskID: nil, select: false))
        #expect(try parse(["open", "--task", "T", "docs/a.md", "--select"]) == .open(path: "docs/a.md", taskID: "T", select: true))
        #expect(throws: CLIUsageError.self) { try parse(["open"]) }
        #expect(throws: CLIUsageError.self) { try parse(["open", "a.md", "b.md"]) }
        #expect(throws: CLIUsageError.self) { try parse(["open", "--bogus", "a.md"]) }
        #expect(throws: CLIUsageError.self) { try parse(["open", "a.md", "--task"]) }
    }

    @Test func theOpenRequestRoundTrips() throws {
        let request = CLIRequest.openMarkdown(.init(path: "/tmp/a b.md", tabID: UUID(), select: true))
        let line = try CLILineCodec.encode(request)
        #expect(String(decoding: line, as: UTF8.self).contains("\"command\":\"markdown.open\""))
        #expect(try CLILineCodec.decode(CLIRequest.self, from: line.dropLast()) == request)
    }

    @Test func onlyMarkdownExtensionsCount() {
        #expect(MarkdownFileKind.isMarkdown(path: "/a/README.md"))
        #expect(MarkdownFileKind.isMarkdown(path: "/a/notes.MARKDOWN"))
        #expect(!MarkdownFileKind.isMarkdown(path: "/a/notes.txt"))
        #expect(!MarkdownFileKind.isMarkdown(path: "/a/md"))
    }

    // MARK: Alerts

    @Test func onlyAnExistingMarkdownFileOpensAsATab() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "MarkdownTabTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory.appending(path: "folder.md"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let notes = directory.appending(path: "notes.md")
        let text = directory.appending(path: "notes.txt")
        try Data("hi".utf8).write(to: notes)
        try Data("hi".utf8).write(to: text)

        #expect(MarkdownFileKind.opensAsTab(path: notes.path))
        #expect(!MarkdownFileKind.opensAsTab(path: directory.appending(path: "missing.md").path))
        #expect(!MarkdownFileKind.opensAsTab(path: directory.appending(path: "folder.md").path))
        #expect(!MarkdownFileKind.opensAsTab(path: text.path))
    }

    @Test func theAlertsNameTheFiles() {
        let close = MarkdownUnsavedChanges.closeAlertText(fileName: "README.md")
        #expect(close.title == "Save changes to README.md?")
        #expect(close.saveTitle == "Save")

        let one = MarkdownUnsavedChanges.quitAlertText(fileNames: ["README.md"])
        #expect(one.title == "You have unsaved changes in 1 file.")
        #expect(one.message.contains("• README.md"))
        #expect(one.saveTitle == "Save")

        let two = MarkdownUnsavedChanges.quitAlertText(fileNames: ["a.md", "b.md"])
        #expect(two.title == "You have unsaved changes in 2 files.")
        #expect(two.saveTitle == "Save All")

        let removal = MarkdownUnsavedChanges.removalAlertText(fileNames: ["a.md", "b.md"], verb: "Archive")
        #expect(removal.title == "Archive this task with unsaved changes in 2 files?")
        #expect(removal.message.contains("• a.md\n• b.md"))

        let overwrite = MarkdownUnsavedChanges.overwriteAlertText(fileName: "README.md")
        #expect(overwrite.title == "README.md changed on disk.")
        #expect(overwrite.message == "Saving will replace the changes made outside Plume.")
        #expect(overwrite.saveTitle == "Save Anyway")
    }
}
