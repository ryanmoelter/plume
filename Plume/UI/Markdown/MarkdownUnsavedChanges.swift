import AppKit
import SwiftData
import UniformTypeIdentifiers

/// What the user chose in an unsaved-changes alert.
enum UnsavedChangesChoice {
    case save
    case discard
    case cancel
}

/// The alerts that guard a markdown tab's unsaved changes, and the actions
/// its chip and the menu bar share. `TaskStore` stays free of UI; every
/// close, removal and quit asks here first.
@MainActor
enum MarkdownUnsavedChanges {
    struct AlertText: Equatable {
        let title: String
        let message: String
        let saveTitle: String
    }

    nonisolated static func closeAlertText(fileName: String) -> AlertText {
        AlertText(
            title: "Save changes to \(fileName)?",
            message: "Your changes will be lost if you don't save them.",
            saveTitle: "Save"
        )
    }

    nonisolated static func removalAlertText(fileNames: [String], verb: String) -> AlertText {
        let list = fileNames.map { "• \($0)" }.joined(separator: "\n")
        let noun = fileNames.count == 1 ? "a file" : "\(fileNames.count) files"
        return AlertText(
            title: "\(verb) this task with unsaved changes in \(noun)?",
            message: list + "\n\nYour changes will be lost if you don't save them.",
            saveTitle: fileNames.count == 1 ? "Save" : "Save All"
        )
    }

    nonisolated static func quitAlertText(fileNames: [String]) -> AlertText {
        let noun = fileNames.count == 1 ? "1 file" : "\(fileNames.count) files"
        return AlertText(
            title: "You have unsaved changes in \(noun).",
            message: fileNames.map { "• \($0)" }.joined(separator: "\n")
                + "\n\nYour changes will be lost if you don't save them.",
            saveTitle: fileNames.count == 1 ? "Save" : "Save All"
        )
    }

    static func ask(_ text: AlertText) -> UnsavedChangesChoice {
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.message
        alert.addButton(withTitle: text.saveTitle)
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don't Save")
        discard.hasDestructiveAction = true
        alert.alertStyle = .warning
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .cancel
        }
    }

    static func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "The file couldn't be saved."
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// Runs `close` once the tab's unsaved changes are saved or discarded. A
    /// failed save keeps the tab open, and typing during the save asks again.
    static func confirmClose(_ tab: TaskTab, then close: @escaping () -> Void) {
        guard let document = unsavedDocument(of: tab) else { return close() }
        switch ask(closeAlertText(fileName: document.fileName)) {
        case .save:
            Task {
                do {
                    try await document.save()
                    confirmClose(tab, then: close)
                } catch {
                    showError(error)
                }
            }
        case .discard: close()
        case .cancel: break
        }
    }

    /// Runs `proceed` once every unsaved markdown tab of `task` is saved or
    /// discarded. Typing during the save asks again.
    static func confirmRemoval(of task: WorkTask, verb: String, then proceed: @escaping () -> Void) {
        let documents = task.tabs.compactMap(unsavedDocument(of:))
        guard !documents.isEmpty else { return proceed() }
        switch ask(removalAlertText(fileNames: documents.map(\.fileName), verb: verb)) {
        case .save:
            Task {
                do {
                    for document in documents { try await document.save() }
                    confirmRemoval(of: task, verb: verb, then: proceed)
                } catch {
                    showError(error)
                }
            }
        case .discard: proceed()
        case .cancel: break
        }
    }

    /// Whether quitting may go on. Saves on the main thread, since the quit
    /// can't wait on a task.
    static func confirmQuit(store: MarkdownDocumentStore = .shared) -> Bool {
        let documents = store.unsavedDocuments
        guard !documents.isEmpty else { return true }
        switch ask(quitAlertText(fileNames: documents.map(\.fileName))) {
        case .save:
            do {
                for document in documents { try document.saveNow() }
                return true
            } catch {
                showError(error)
                return false
            }
        case .discard: return true
        case .cancel: return false
        }
    }

    private static func unsavedDocument(of tab: TaskTab) -> MarkdownDocument? {
        guard tab.kind == .markdown, let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id),
              document.needsSave else { return nil }
        return document
    }
}

/// What a markdown tab's chip and the menu bar do to it.
@MainActor
enum MarkdownTabActions {
    static func save(_ tab: TaskTab) {
        guard let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id) else { return }
        Task {
            do {
                try await document.save()
            } catch {
                MarkdownUnsavedChanges.showError(error)
            }
        }
    }

    static func revealInFinder(_ tab: TaskTab) {
        guard let path = tab.markdownPath else { return }
        revealInFinder(path: path)
    }

    static func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        Task.detached(priority: .userInitiated) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Asks for a markdown file with a modal panel starting in `directory`,
    /// and opens it as a tab of `task`.
    static func chooseAndOpen(in task: WorkTask, context: ModelContext) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = MarkdownFileKind.extensions.compactMap { UTType(filenameExtension: $0) } + [.plainText]
        let selected = task.orderedTabs.first { $0.id == task.selectedTabID }
        if let directory = selected.flatMap({ TabDirectoryStore.shared.directory(for: $0) }) {
            panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        TaskStore.openMarkdownTab(path: url.path, in: task, context: context)
    }
}

/// Opens a markdown file a chat link names as a tab of the task on screen,
/// in the window the click came from. Each `TaskDetailView` registers
/// itself, as for `PullRequestOpening`.
@MainActor
final class MarkdownTabOpening {
    static let shared = MarkdownTabOpening()

    private final class Entry {
        weak var window: NSWindow?
        var handler: (String) -> Void

        init(handler: @escaping (String) -> Void) {
            self.handler = handler
        }
    }

    private var entries: [UUID: Entry] = [:]

    func register(owner: UUID, handler: @escaping (String) -> Void) {
        if let entry = entries[owner] {
            entry.handler = handler
        } else {
            entries[owner] = Entry(handler: handler)
        }
    }

    func setWindow(_ window: NSWindow?, for owner: UUID) {
        entries[owner]?.window = window
    }

    func unregister(owner: UUID) {
        entries[owner] = nil
    }

    /// False when no task is on screen in the key or main window, so the
    /// caller falls back to revealing the file.
    @discardableResult
    func open(path: String) -> Bool {
        let windows = entries.mapValues { $0.window?.windowNumber }
        guard let owner = PullRequestOpening.owner(
            among: windows, keyWindow: NSApp.keyWindow?.windowNumber, mainWindow: NSApp.mainWindow?.windowNumber
        ), let entry = entries[owner] else { return false }
        entry.handler(path)
        return true
    }
}
