import AppKit
import Foundation
import SwiftData
import Testing

@testable import Plume

/// Closing a tab, removing a task and quitting each ask about unsaved
/// markdown, and go on only once every file is saved or discarded. Cancel, a
/// failed save and a declined overwrite all keep the text and stop the action.
@MainActor
@Suite(.hangGuard)
final class MarkdownUnsavedChangesTests {
    private let context: ModelContext
    private let task: WorkTask
    private let directory: URL
    private let quitStore = MarkdownDocumentStore()
    private var opened: [UUID] = []

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        task = TaskStore.createTask(in: context, siblings: [])
        try context.save()
        directory = FileManager.default.temporaryDirectory
            .appending(path: "MarkdownUnsavedChangesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    isolated deinit {
        for id in opened {
            MarkdownDocumentStore.shared.forget(tabID: id)
            quitStore.forget(tabID: id)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Presses one named button per alert, and records what each alert said.
    @MainActor private final class Answers {
        private var buttons: [String]
        private(set) var titles: [String] = []
        private(set) var messages: [String] = []
        /// Runs while the numbered alert is up, before its button is pressed.
        var whileShowing: [Int: () async -> Void] = [:]

        init(_ buttons: String...) {
            self.buttons = buttons
        }

        private func press(_ alert: NSAlert) -> NSApplication.ModalResponse {
            titles.append(alert.messageText)
            messages.append(alert.informativeText)
            guard !buttons.isEmpty else {
                Issue.record("Unexpected alert: \(alert.messageText)")
                return .abort
            }
            let title = buttons.removeFirst()
            // An alert given no buttons shows OK.
            if title == "OK", alert.buttons.isEmpty { return .alertFirstButtonReturn }
            guard let index = alert.buttons.firstIndex(where: { $0.title == title }) else {
                Issue.record("No \(title) button among \(alert.buttons.map(\.title))")
                return .abort
            }
            return NSApplication.ModalResponse(NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
        }

        var presenter: MarkdownUnsavedChanges.Presenter {
            .init(
                show: { alert, _ in
                    await self.whileShowing[self.titles.count]?()
                    return self.press(alert)
                },
                showModally: { self.press($0) }
            )
        }
    }

    private final class Flag {
        var count = 0
    }

    private func url(_ name: String) -> URL { directory.appending(path: name) }
    private func disk(_ name: String) throws -> String { try String(contentsOf: url(name), encoding: .utf8) }

    /// A tab on `name`, holding "saved" on disk and "edited saved" in the editor.
    private func editedTab(_ name: String, in store: MarkdownDocumentStore = .shared) async throws -> (TaskTab, MarkdownDocument) {
        try Data("saved".utf8).write(to: url(name))
        let tab = TaskStore.openFileTab(path: url(name).path, in: task, context: context)
        try context.save()
        opened.append(tab.id)
        let document = store.document(for: tab.id, path: url(name).path)
        await document.loaded()
        edit(document, inserting: "edited ")
        try #require(document.needsSave)
        return (tab, document)
    }

    private func edit(_ document: MarkdownDocument, inserting text: String) {
        document.editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        document.editor.textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func changeOnDisk(_ name: String, under document: MarkdownDocument) async throws {
        try Data("outside".utf8).write(to: url(name))
        await document.checkDisk()
        try #require(document.saveReplacesOutsideChange)
    }

    private func makeDirectoryReadOnly() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
    }

    // MARK: Close

    private func close(_ tab: TaskTab, _ answers: Answers) async -> Int {
        let closed = Flag()
        await MarkdownUnsavedChanges.confirmClose(tab, presenter: answers.presenter) { closed.count += 1 }?.value
        return closed.count
    }

    @Test func closingACleanTabAsksNothing() async throws {
        let (tab, document) = try await editedTab("a.md")
        try await document.save()
        let answers = Answers()
        let closed = Flag()
        let question = MarkdownUnsavedChanges.confirmClose(tab, presenter: answers.presenter) { closed.count += 1 }
        #expect(question == nil)
        #expect(closed.count == 1)
        #expect(answers.titles.isEmpty)
    }

    @Test func savingOnCloseWritesTheFileThenCloses() async throws {
        let (tab, document) = try await editedTab("a.md")
        let answers = Answers("Save")
        #expect(await close(tab, answers) == 1)
        #expect(try disk("a.md") == "edited saved")
        #expect(!document.needsSave)
        #expect(answers.titles == ["Save changes to a.md?"])
    }

    @Test func discardingOnCloseClosesWithoutWriting() async throws {
        let (tab, _) = try await editedTab("a.md")
        #expect(await close(tab, Answers("Don't Save")) == 1)
        #expect(try disk("a.md") == "saved")
    }

    @Test func cancellingACloseKeepsTheTabAndTheEdits() async throws {
        let (tab, document) = try await editedTab("a.md")
        #expect(await close(tab, Answers("Cancel")) == 0)
        #expect(try disk("a.md") == "saved")
        #expect(document.text == "edited saved")
        #expect(document.needsSave)
    }

    @Test func aFailedSaveKeepsTheTabOpenAndShowsTheError() async throws {
        let (tab, document) = try await editedTab("a.md")
        try makeDirectoryReadOnly()
        let answers = Answers("Save", "OK")
        #expect(await close(tab, answers) == 0)
        #expect(answers.titles.last == "The file couldn't be saved.")
        #expect(answers.messages.last?.contains("a.md") == true)
        #expect(document.needsSave)
        #expect(document.text == "edited saved")
    }

    @Test func decliningTheOverwriteKeepsTheTabAndBothTexts() async throws {
        let (tab, document) = try await editedTab("a.md")
        try await changeOnDisk("a.md", under: document)
        let answers = Answers("Save", "Cancel")
        #expect(await close(tab, answers) == 0)
        #expect(answers.titles.last == "a.md changed on disk.")
        #expect(try disk("a.md") == "outside")
        #expect(document.text == "edited saved")
    }

    @Test func acceptingTheOverwriteSavesAndCloses() async throws {
        let (tab, document) = try await editedTab("a.md")
        try await changeOnDisk("a.md", under: document)
        #expect(await close(tab, Answers("Save", "Save Anyway")) == 1)
        #expect(try disk("a.md") == "edited saved")
    }

    @Test func typingDuringTheSaveAsksAgain() async throws {
        let (tab, document) = try await editedTab("a.md")
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        document.writeGate.willWrite = { generation in
            guard generation == 1 else { return }
            signal.yield()
            release.wait()
        }
        let answers = Answers("Save", "Cancel")
        let closed = Flag()
        let question = MarkdownUnsavedChanges.confirmClose(tab, presenter: answers.presenter) { closed.count += 1 }
        Task {
            await question?.value
            signal.finish()
        }
        var writing = entered.makeAsyncIterator()
        try #require(await writing.next() != nil, "The question ended without saving")
        edit(document, inserting: "more ")
        release.signal()
        await question?.value

        #expect(answers.titles.count == 2)
        #expect(closed.count == 0)
        #expect(document.text == "more edited saved")
        #expect(document.needsSave)
    }

    @Test func aSecondCloseWhileAskingStartsNoSecondQuestion() async throws {
        let (tab, _) = try await editedTab("a.md")
        let answers = Answers("Cancel")
        let closed = Flag()
        var second: Task<Void, Never>?
        answers.whileShowing[0] = {
            second = MarkdownUnsavedChanges.confirmClose(tab, presenter: answers.presenter) { closed.count += 1 }
        }
        #expect(await close(tab, answers) == 0)
        #expect(second == nil)
        #expect(closed.count == 0)
        #expect(answers.titles.count == 1)

        #expect(await close(tab, Answers("Don't Save")) == 1)
    }

    @Test func aTabDeletedWhileAskingIsNotClosedAgain() async throws {
        let (tab, _) = try await editedTab("a.md")
        let answers = Answers("Don't Save")
        answers.whileShowing[0] = { [context] in
            context.delete(tab)
            try? context.save()
        }
        #expect(await close(tab, answers) == 0)
    }

    // MARK: Removal

    private func remove(_ answers: Answers) async -> Int {
        let removed = Flag()
        await MarkdownUnsavedChanges.confirmRemoval(of: task, verb: "Delete", presenter: answers.presenter) {
            removed.count += 1
        }?.value
        return removed.count
    }

    @Test func removingATaskWithNothingUnsavedAsksNothing() async throws {
        let (_, document) = try await editedTab("a.md")
        try await document.save()
        let answers = Answers()
        #expect(await remove(answers) == 1)
        #expect(answers.titles.isEmpty)
    }

    @Test func savingOnRemovalWritesEveryFileThenRemoves() async throws {
        _ = try await editedTab("a.md")
        _ = try await editedTab("b.md")
        let answers = Answers("Save All")
        #expect(await remove(answers) == 1)
        #expect(try disk("a.md") == "edited saved")
        #expect(try disk("b.md") == "edited saved")
        #expect(answers.titles == ["Delete this task with unsaved changes in 2 files?"])
    }

    @Test func discardingOnRemovalRemovesWithoutWriting() async throws {
        _ = try await editedTab("a.md")
        #expect(await remove(Answers("Don't Save")) == 1)
        #expect(try disk("a.md") == "saved")
    }

    @Test func cancellingARemovalKeepsTheTaskAndTheEdits() async throws {
        let (_, document) = try await editedTab("a.md")
        #expect(await remove(Answers("Cancel")) == 0)
        #expect(try disk("a.md") == "saved")
        #expect(document.needsSave)
    }

    @Test func aFailedSaveStopsTheRemoval() async throws {
        let (_, document) = try await editedTab("a.md")
        try makeDirectoryReadOnly()
        let answers = Answers("Save", "OK")
        #expect(await remove(answers) == 0)
        #expect(answers.titles.last == "The file couldn't be saved.")
        #expect(document.needsSave)
    }

    @Test func decliningOneOverwriteStopsTheRemovalAndSavesNothing() async throws {
        _ = try await editedTab("a.md")
        let (_, changed) = try await editedTab("b.md")
        try await changeOnDisk("b.md", under: changed)
        #expect(await remove(Answers("Save All", "Cancel")) == 0)
        #expect(try disk("a.md") == "saved")
        #expect(try disk("b.md") == "outside")
    }

    @Test func aTaskDeletedWhileAskingIsNotRemovedAgain() async throws {
        _ = try await editedTab("a.md")
        let answers = Answers("Don't Save")
        answers.whileShowing[0] = { [context, task] in
            context.delete(task)
            try? context.save()
        }
        #expect(await remove(answers) == 0)
    }

    // MARK: Quit

    private func quit(_ answers: Answers) -> Bool {
        MarkdownUnsavedChanges.confirmQuit(store: quitStore, presenter: answers.presenter)
    }

    @Test func quittingWithNothingUnsavedAsksNothing() async throws {
        let (_, document) = try await editedTab("a.md", in: quitStore)
        try await document.save()
        #expect(quit(Answers()))
    }

    @Test func savingOnQuitWritesEveryFileBeforeQuitting() async throws {
        _ = try await editedTab("a.md", in: quitStore)
        _ = try await editedTab("b.md", in: quitStore)
        #expect(quit(Answers("Save All")))
        #expect(try disk("a.md") == "edited saved")
        #expect(try disk("b.md") == "edited saved")
    }

    @Test func discardingOnQuitQuitsWithoutWriting() async throws {
        _ = try await editedTab("a.md", in: quitStore)
        #expect(quit(Answers("Don't Save")))
        #expect(try disk("a.md") == "saved")
    }

    @Test func cancellingAQuitStopsIt() async throws {
        let (_, document) = try await editedTab("a.md", in: quitStore)
        #expect(!quit(Answers("Cancel")))
        #expect(try disk("a.md") == "saved")
        #expect(document.needsSave)
    }

    @Test func aFailedSaveStopsTheQuit() async throws {
        let (_, document) = try await editedTab("a.md", in: quitStore)
        try makeDirectoryReadOnly()
        let answers = Answers("Save", "OK")
        #expect(!quit(answers))
        #expect(answers.titles.last == "The file couldn't be saved.")
        #expect(document.needsSave)
    }

    @Test func decliningOneOverwriteStopsTheQuitAndSavesNothing() async throws {
        _ = try await editedTab("a.md", in: quitStore)
        let (_, changed) = try await editedTab("b.md", in: quitStore)
        try await changeOnDisk("b.md", under: changed)
        #expect(!quit(Answers("Save All", "Cancel")))
        #expect(try disk("a.md") == "saved")
        #expect(try disk("b.md") == "outside")
    }

    /// Escape and a sheet that ends without a button must never discard.
    @Test(arguments: [NSApplication.ModalResponse.abort, .stop, .cancel])
    func anEndingThatIsNoButtonCancels(response: NSApplication.ModalResponse) async throws {
        _ = try await editedTab("a.md", in: quitStore)
        let presenter = MarkdownUnsavedChanges.Presenter(show: { _, _ in response }, showModally: { _ in response })
        #expect(!MarkdownUnsavedChanges.confirmQuit(store: quitStore, presenter: presenter))
    }
}
