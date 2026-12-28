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
    /// Shows an alert and returns the button pressed. A test answers in the
    /// user's place.
    struct Presenter {
        /// A sheet on the window, which keeps the main run loop running while
        /// it waits; app-modal only when there is no window.
        var show: (NSAlert, NSWindow?) async -> NSApplication.ModalResponse
        /// App-modal, for a caller that can't wait on a task.
        var showModally: (NSAlert) -> NSApplication.ModalResponse

        static let live = Presenter(
            show: { await MarkdownUnsavedChanges.present($0, in: $1) },
            showModally: { $0.runModal() }
        )
    }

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

    private static func choiceAlert(_ text: AlertText) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.message
        alert.addButton(withTitle: text.saveTitle)
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don't Save")
        discard.hasDestructiveAction = true
        alert.alertStyle = .warning
        return alert
    }

    private static func choice(for response: NSApplication.ModalResponse) -> UnsavedChangesChoice {
        switch response {
        case .alertFirstButtonReturn: .save
        case .alertThirdButtonReturn: .discard
        default: .cancel
        }
    }

    #if DEBUG
    /// The sheets `present` is waiting on, in the order they were shown, for
    /// the control server's `markdown.alert`.
    private(set) static var shownSheets: [NSAlert] = []
    #endif

    private static func present(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window else { return alert.runModal() }
        #if DEBUG
        shownSheets.append(alert)
        defer { shownSheets.removeAll { $0 === alert } }
        #endif
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
    }

    nonisolated static func overwriteAlertText(fileName: String) -> AlertText {
        AlertText(
            title: "\(fileName) changed on disk.",
            message: "Saving will replace the changes made outside Plume.",
            saveTitle: "Save Anyway"
        )
    }

    /// Whether a save the user asked for may go on. Saving over a change
    /// made outside Plume asks first.
    static func confirmOverwrite(
        _ document: MarkdownDocument, in window: NSWindow?, presenter: Presenter = .live
    ) async -> Bool {
        guard document.saveReplacesOutsideChange else { return true }
        return await presenter.show(overwriteAlert(fileName: document.fileName), window) == .alertFirstButtonReturn
    }

    private static func confirmOverwriteModally(_ document: MarkdownDocument, presenter: Presenter) -> Bool {
        guard document.saveReplacesOutsideChange else { return true }
        return presenter.showModally(overwriteAlert(fileName: document.fileName)) == .alertFirstButtonReturn
    }

    private static func overwriteAlert(fileName: String) -> NSAlert {
        let text = overwriteAlertText(fileName: fileName)
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.message
        alert.addButton(withTitle: text.saveTitle)
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        return alert
    }

    static func showError(_ error: Error, in window: NSWindow?, presenter: Presenter = .live) async {
        _ = await presenter.show(errorAlert(error), window)
    }

    private static func errorAlert(_ error: Error) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "The file couldn't be saved."
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        return alert
    }

    /// The window an alert about `task` attaches to.
    static func window(for task: WorkTask?) -> NSWindow? {
        CLICommandHandler.shared.window(showing: task?.id) ?? NSApp.keyWindow ?? NSApp.mainWindow
    }

    /// Tabs and tasks with a question already on screen, so a second request
    /// doesn't queue a second sheet behind it.
    private static var asking: Set<UUID> = []

    /// Runs `close` once the tab's unsaved changes are saved or discarded. A
    /// failed save keeps the tab open, and typing during the save asks again.
    /// Returns the question it started, or nil when it asked nothing.
    @discardableResult
    static func confirmClose(
        _ tab: TaskTab, presenter: Presenter = .live, then close: @escaping () -> Void
    ) -> Task<Void, Never>? {
        guard unsavedDocument(of: tab) != nil else {
            close()
            return nil
        }
        guard asking.insert(tab.id).inserted else { return nil }
        return Task {
            await askToClose(tab, presenter: presenter, then: close)
            asking.remove(tab.id)
        }
    }

    private static func askToClose(_ tab: TaskTab, presenter: Presenter, then close: () -> Void) async {
        guard isLive(tab) else { return }
        guard let document = unsavedDocument(of: tab) else { return close() }
        let window = window(for: tab.task)
        switch choice(for: await presenter.show(choiceAlert(closeAlertText(fileName: document.fileName)), window)) {
        case .save:
            guard await confirmOverwrite(document, in: window, presenter: presenter) else { return }
            do {
                try await document.save()
            } catch {
                return await showError(error, in: window, presenter: presenter)
            }
            await askToClose(tab, presenter: presenter, then: close)
        case .discard:
            if isLive(tab) { close() }
        case .cancel: break
        }
    }

    /// Runs `proceed` once every unsaved markdown tab of `task` is saved or
    /// discarded. Typing during the save asks again. Returns the question it
    /// started, or nil when it asked nothing.
    @discardableResult
    static func confirmRemoval(
        of task: WorkTask, verb: String, presenter: Presenter = .live, then proceed: @escaping () -> Void
    ) -> Task<Void, Never>? {
        guard task.tabs.contains(where: { unsavedDocument(of: $0) != nil }) else {
            proceed()
            return nil
        }
        guard asking.insert(task.id).inserted else { return nil }
        return Task {
            await askToRemove(task, verb: verb, presenter: presenter, then: proceed)
            asking.remove(task.id)
        }
    }

    private static func askToRemove(
        _ task: WorkTask, verb: String, presenter: Presenter, then proceed: () -> Void
    ) async {
        guard isLive(task) else { return }
        let documents = task.tabs.compactMap(unsavedDocument(of:))
        guard !documents.isEmpty else { return proceed() }
        let window = window(for: task)
        let text = removalAlertText(fileNames: documents.map(\.fileName), verb: verb)
        switch choice(for: await presenter.show(choiceAlert(text), window)) {
        case .save:
            for document in documents {
                guard await confirmOverwrite(document, in: window, presenter: presenter) else { return }
            }
            do {
                for document in documents { try await document.save() }
            } catch {
                return await showError(error, in: window, presenter: presenter)
            }
            await askToRemove(task, verb: verb, presenter: presenter, then: proceed)
        case .discard:
            if isLive(task) { proceed() }
        case .cancel: break
        }
    }

    /// Whether quitting may go on. App-modal, and saves on the main thread,
    /// since `applicationShouldTerminate` can't wait on a task.
    static func confirmQuit(store: MarkdownDocumentStore = .shared, presenter: Presenter = .live) -> Bool {
        let documents = store.unsavedDocuments
        guard !documents.isEmpty else { return true }
        let text = quitAlertText(fileNames: documents.map(\.fileName))
        switch choice(for: presenter.showModally(choiceAlert(text))) {
        case .save:
            guard documents.allSatisfy({ confirmOverwriteModally($0, presenter: presenter) }) else { return false }
            do {
                for document in documents { try document.saveNow() }
                return true
            } catch {
                _ = presenter.showModally(errorAlert(error))
                return false
            }
        case .discard: return true
        case .cancel: return false
        }
    }

    /// False once deleted, which a save's await gives the user time to do.
    private static func isLive(_ model: some PersistentModel) -> Bool {
        model.modelContext != nil && !model.isDeleted
    }

    private static func unsavedDocument(of tab: TaskTab) -> MarkdownDocument? {
        guard tab.fileContent == .markdown, let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id),
              document.needsSave else { return nil }
        return document
    }
}

/// What a file tab's chip and the menu bar do to it.
@MainActor
enum FileTabActions {
    /// A no-op unless the document `canSave`, since a menu item's enabled
    /// state can lag the document.
    static func save(_ tab: TaskTab) {
        guard let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id), document.canSave else { return }
        let window = MarkdownUnsavedChanges.window(for: tab.task)
        Task {
            guard await MarkdownUnsavedChanges.confirmOverwrite(document, in: window) else { return }
            do {
                try await document.save()
            } catch {
                await MarkdownUnsavedChanges.showError(error, in: window)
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

    static func openInDefaultApp(path: String) {
        let url = URL(fileURLWithPath: path)
        Task.detached(priority: .userInitiated) { NSWorkspace.shared.open(url) }
    }

    /// Asks for a file with a modal panel starting in `directory`,
    /// and opens it as a tab of `task` in `pane`, or the focused pane when nil.
    static func chooseAndOpen(in task: WorkTask, pane: Int? = nil, directory: String?, context: ModelContext) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = FileTabContent.allCases
            .flatMap(\.extensions).compactMap { UTType(filenameExtension: $0) } + [.plainText]
        let filter = FileTabPanelFilter()
        panel.delegate = filter
        if let directory {
            panel.directoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        }
        // The panel holds its delegate weakly.
        let response = withExtendedLifetime(filter) { panel.runModal() }
        guard response == .OK, let url = panel.url else { return }
        TaskStore.openFileTab(path: url.path, in: task, pane: pane, context: context)
    }
}

/// A type the panel allows covers every extension of that type, and no tab
/// shows some of them, such as `.svgz` and `.mpg4`.
final class FileTabPanelFilter: NSObject, NSOpenSavePanelDelegate {
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        !Self.refuses(url.path, type: try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
    }

    nonisolated static func refuses(_ path: String, type: UTType?) -> Bool {
        guard FileTabContent(path: path) == nil, let type else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }
}

/// Opens a file a chat link names as a tab of the task on screen,
/// in the window the click came from. Each `TaskDetailView` registers
/// itself.
@MainActor
final class FileTabOpening {
    static let shared = FileTabOpening()

    private final class Entry {
        weak var window: NSWindow?
        /// Nil while the view shows a task that takes no file tabs.
        var handler: ((String, UUID?) -> Void)?
    }

    private var entries: [UUID: Entry] = [:]

    func register(owner: UUID, handler: @escaping (String, UUID?) -> Void) {
        entry(for: owner).handler = handler
    }

    /// Keeps the owner's window, which `WindowProbe` reports only once, for
    /// when it registers again.
    func suspend(owner: UUID) {
        entry(for: owner).handler = nil
    }

    func setWindow(_ window: NSWindow?, for owner: UUID) {
        entries[owner]?.window = window
    }

    func unregister(owner: UUID) {
        entries[owner] = nil
    }

    private func entry(for owner: UUID) -> Entry {
        if let entry = entries[owner] { return entry }
        let entry = Entry()
        entries[owner] = entry
        return entry
    }

    /// False when no task that takes file tabs is on screen in the key
    /// or main window, so the caller falls back to revealing the file. A new
    /// tab goes beside `besideTab` when given.
    @discardableResult
    func open(path: String, besideTab: UUID? = nil) -> Bool {
        let windows = entries.filter { $0.value.handler != nil }.mapValues { $0.window?.windowNumber }
        var found = PullRequestOpening.owner(
            among: windows, keyWindow: NSApp.keyWindow?.windowNumber, mainWindow: NSApp.mainWindow?.windowNumber
        )
        #if DEBUG
        // A driven scratch instance is never active, so it has no key window.
        if found == nil, !NSApp.isActive, windows.count == 1 { found = windows.keys.first }
        #endif
        guard let owner = found, let handler = entries[owner]?.handler else { return false }
        handler(path, besideTab)
        return true
    }
}
