#if DEBUG
import AppKit
import Foundation
import SwiftData

/// `taskID` is a task's ID or a substring of its title; without it, the
/// frontmost window's selected task.
nonisolated struct MarkdownOpenParams: Decodable, Equatable {
    var path: String
    var taskID: String?
}

/// Names a markdown tab by `tabID`, or by a substring of its title; without
/// either, the frontmost window's selected tab.
nonisolated struct MarkdownTabParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
}

nonisolated struct MarkdownStateResult: Encodable, Equatable {
    struct Selection: Encodable, Equatable {
        let location: Int
        let length: Int
    }

    let tabID: UUID
    let taskID: UUID?
    let path: String
    /// `loading`, `loaded` or `failed`; `error` says why it failed, or why
    /// a reload couldn't read the file.
    let loadState: String
    let error: String?
    let isDirty: Bool
    let diskState: String
    /// In UTF-16 code units, as `selection` counts.
    let length: Int
    let selection: Selection
    /// Set by `markdown.save` only: whether the save replaced a change made
    /// outside Plume, which File ▸ Save would have asked about first.
    var overwroteOutsideChange: Bool?
}

/// `markdown.open`, `markdown.state` and `markdown.save`. The File menu's
/// open panel is modal, so a driver opens a file here instead.
@MainActor
enum ControlMarkdownCommands {
    static func open(_ params: MarkdownOpenParams) async throws -> MarkdownStateResult {
        let path = (params.path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw ControlError.badParams("path must be absolute") }
        guard MarkdownFileKind.isMarkdown(path: path) else { throw ControlError.badParams("not a markdown file: \(path)") }
        guard MarkdownFileKind.isRegularFile(path: path) else { throw ControlError.notFound("file \(path)") }
        guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
        let task: WorkTask
        if let name = params.taskID {
            task = try ControlTabCommands.task(name, among: try ControlTabCommands.liveTasks(in: window.context))
        } else {
            guard let id = window.selectedTaskID(), let selected = window.task(id) else {
                throw ControlError.notFound("a selected task")
            }
            task = selected
        }
        guard TaskStore.canAddTab(.markdown, to: task) else { throw ControlError.badParams("that task takes no markdown tabs") }
        let tab = TaskStore.openMarkdownTab(path: path, in: task, context: window.context)
        let document = MarkdownDocumentStore.shared.document(for: tab.id, path: tab.markdownPath ?? path)
        await document.loaded()
        return state(of: tab, document: document)
    }

    static func state(_ params: MarkdownTabParams) throws -> MarkdownStateResult {
        let tab = try markdownTab(params)
        return state(of: tab, document: MarkdownDocumentStore.shared.existingDocument(for: tab.id))
    }

    static func save(_ params: MarkdownTabParams) async throws -> MarkdownStateResult {
        let tab = try markdownTab(params)
        guard let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id) else {
            throw ControlError.notFound("an open document for tab \(tab.id)")
        }
        let overwrites = document.saveReplacesOutsideChange
        do {
            try await document.save()
        } catch {
            throw ControlError.io(error.localizedDescription)
        }
        var result = state(of: tab, document: document)
        result.overwroteOutsideChange = overwrites
        return result
    }

    private static func markdownTab(_ params: MarkdownTabParams) throws -> TaskTab {
        let tab: TaskTab
        if params.tabID != nil || params.label != nil {
            let tasks = try ControlTabCommands.liveTasks(in: try ControlTabCommands.frontmostContext())
            tab = try ControlTabCommands.tab(id: params.tabID, label: params.label, among: tasks)
        } else {
            guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
            guard let task = window.selectedTaskID().flatMap(window.task),
                  let selected = task.liveTabs.first(where: { $0.id == task.selectedTabID })
            else { throw ControlError.notFound("a selected tab") }
            tab = selected
        }
        guard tab.kind == .markdown else { throw ControlError.badParams("tab \(tab.id) isn't a markdown tab") }
        return tab
    }

    private static func state(of tab: TaskTab, document: MarkdownDocument?) -> MarkdownStateResult {
        let selection = document?.editor.textView.selectedRange() ?? NSRange(location: 0, length: 0)
        var error = document?.diskError
        if case .failed(let message) = document?.loadState { error = message }
        return MarkdownStateResult(
            tabID: tab.id,
            taskID: tab.task?.id,
            path: document?.path ?? tab.markdownPath ?? "",
            loadState: document?.loadState.word ?? "unopened",
            error: error,
            isDirty: document?.isDirty ?? false,
            diskState: document?.diskState.rawValue ?? MarkdownDocument.DiskState.inSync.rawValue,
            length: (document?.text as NSString?)?.length ?? 0,
            selection: .init(location: selection.location, length: selection.length)
        )
    }
}
#endif
