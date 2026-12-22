#if DEBUG
import AppKit
import AVFoundation
import Foundation
import SwiftData

/// `taskID` is a task's ID or a substring of its title; without it, the
/// frontmost window's selected task.
nonisolated struct MarkdownOpenParams: Decodable, Equatable {
    var path: String
    var taskID: String?
}

/// Names a file tab by `tabID`, or by a substring of its title; without
/// either, the frontmost window's selected tab. `maxLength` caps the `text`
/// `markdown.state` returns, in UTF-16 units.
nonisolated struct MarkdownTabParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
    var maxLength: Int?
}

/// Zooms an image tab, named as in `MarkdownTabParams`, to `percent` of its
/// natural size, or to fit without one. `animated` is false unless given.
nonisolated struct FileZoomParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
    var percent: Double?
    var animated: Bool?
}

/// `press` names a button of the shown unsaved-changes alert by its title.
nonisolated struct MarkdownAlertParams: Decodable, Equatable {
    var press: String?
}

nonisolated struct MarkdownAlertResult: Encodable, Equatable {
    struct Alert: Encodable, Equatable {
        let messageText: String
        let informativeText: String
        let buttons: [String]
        let windowNumber: Int
    }

    /// Set only when a press was asked for.
    var pressed: String?
    /// The alert shown after any press; null when none is.
    var alert: Alert?

    private enum CodingKeys: String, CodingKey { case pressed, alert }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(pressed, forKey: .pressed)
        try container.encode(alert, forKey: .alert)
    }
}

nonisolated struct MarkdownStateResult: Encodable, Equatable {
    struct Selection: Encodable, Equatable {
        let location: Int
        let length: Int
    }

    let tabID: UUID
    let taskID: UUID?
    let path: String
    /// `markdown`, `image` or `video`.
    let content: String
    /// For markdown, `loading`, `loaded` or `failed`; `error` says why it
    /// failed, or why a reload couldn't read the file. For media, the word
    /// of its `FileMediaDocument.Phase`, and `error` its `FileMediaFailure`.
    let loadState: String
    let error: String?
    let isDirty: Bool
    let diskState: String
    /// In UTF-16 code units, as `selection` counts.
    let length: Int
    let selection: Selection
    /// The editor's text, set by `markdown.state` only, and cut to its
    /// `maxLength` when one is given.
    var text: String?
    /// Set by `markdown.save` only: whether the save replaced a change made
    /// outside Plume, which File ▸ Save would have asked about first.
    var overwroteOutsideChange: Bool?
    /// Set for an image or video tab that has been shown.
    var media: MediaState?

    struct MediaState: Encodable, Equatable {
        /// In points, absent while nothing is shown.
        let width: Double?
        let height: Double?
        /// How many versions of the file it has shown.
        let loadCount: Int
        /// Seconds into a video, and whether it is playing.
        let position: Double?
        let isPlaying: Bool?
        /// An image's zoom, 100 being its natural size.
        let zoomPercent: Int?
        let isFitted: Bool?
    }
}

/// `markdown.open`, `markdown.state`, `markdown.save`, `markdown.alert`,
/// `markdown.undo` and `markdown.redo`. `open` and `state` also take image
/// and video tabs.
/// The File menu's open panel is modal, so a driver opens a file here
/// instead.
@MainActor
enum ControlMarkdownCommands {
    static func open(_ params: MarkdownOpenParams) async throws -> MarkdownStateResult {
        let path = (params.path as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw ControlError.badParams("path must be absolute") }
        guard FileTabContent(path: path) != nil else { throw ControlError.badParams(FileTabContent.refusal(of: path)) }
        guard FileTabContent.isRegularFile(path: path) else { throw ControlError.notFound("file \(path)") }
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
        guard TaskStore.canAddTab(.file, to: task) else { throw ControlError.badParams("that task takes no file tabs") }
        let tab = TaskStore.openFileTab(path: path, in: task, context: window.context)
        guard tab.fileContent == .markdown else {
            await FileMediaStore.shared.document(for: tab.id, path: tab.markdownPath ?? path).loaded()
            return mediaState(of: tab)
        }
        let document = MarkdownDocumentStore.shared.document(for: tab.id, path: tab.markdownPath ?? path)
        await document.loaded()
        return state(of: tab, document: document)
    }

    static func state(_ params: MarkdownTabParams) throws -> MarkdownStateResult {
        if let maxLength = params.maxLength, maxLength < 0 { throw ControlError.badParams("maxLength must be at least 0") }
        let tab = try fileTab(params)
        guard tab.fileContent == .markdown else { return mediaState(of: tab) }
        let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id)
        var result = state(of: tab, document: document)
        if let text = document?.text as NSString? {
            let end = min(text.length, params.maxLength ?? text.length)
            // A zero-length range still widens to the character at 0.
            result.text = end == 0 ? "" : text.substring(with: text.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: end)))
        }
        return result
    }

    /// Reads, or presses a button of, the unsaved-changes alert shown as a
    /// sheet. When several are waiting, the one attached to its window.
    static func alert(_ params: MarkdownAlertParams) async throws -> MarkdownAlertResult {
        guard let title = params.press else { return MarkdownAlertResult(alert: shownAlert()) }
        guard let alert = attachedAlert() else { throw ControlError.notFound("a shown alert") }
        guard let button = alert.buttons.first(where: { $0.title == title }) else {
            throw ControlError.notFound("button \"\(title)\" among \(alert.buttons.map(\.title))")
        }
        button.performClick(nil)
        // Lets the sheet's continuation resume, and whatever it asks next
        // be shown, before reading.
        try? await Task.sleep(for: .milliseconds(100))
        return MarkdownAlertResult(pressed: title, alert: shownAlert())
    }

    private static func attachedAlert() -> NSAlert? {
        let sheets = MarkdownUnsavedChanges.shownSheets
        return sheets.first { $0.window.sheetParent != nil } ?? sheets.first
    }

    private static func shownAlert() -> MarkdownAlertResult.Alert? {
        guard let alert = attachedAlert() else { return nil }
        return .init(
            messageText: alert.messageText,
            informativeText: alert.informativeText,
            buttons: alert.buttons.map(\.title),
            windowNumber: alert.window.sheetParent?.windowNumber ?? alert.window.windowNumber
        )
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

    /// Edit ▸ Undo and Redo need a key window, which a driven instance
    /// never has, so these reach the editor's undo manager directly.
    static func undo(_ params: MarkdownTabParams, redo: Bool) throws -> MarkdownStateResult {
        let tab = try markdownTab(params)
        guard let document = MarkdownDocumentStore.shared.existingDocument(for: tab.id) else {
            throw ControlError.notFound("an open document for tab \(tab.id)")
        }
        guard let manager = document.editor.textView.undoManager else { throw ControlError.notFound("an undo manager") }
        guard redo ? manager.canRedo : manager.canUndo else {
            throw ControlError.badParams(redo ? "nothing to redo" : "nothing to undo")
        }
        if redo { manager.redo() } else { manager.undo() }
        var result = state(of: tab, document: document)
        result.text = document.text
        return result
    }

    /// A pinch can't be synthesized, so a driver zooms here. The result reads
    /// the zoom before an animated change has run.
    static func zoom(_ params: FileZoomParams) throws -> MarkdownStateResult {
        let tab = try fileTab(MarkdownTabParams(tabID: params.tabID, label: params.label))
        guard let view = FileMediaStore.shared.existingDocument(for: tab.id)?.savedZoom.onScreen?.scrollView else {
            throw ControlError.notFound("an image on screen in tab \(tab.id)")
        }
        let animated = params.animated ?? false
        if let percent = params.percent {
            guard percent > 0 else { throw ControlError.badParams("percent must be above 0") }
            view.zoom(to: percent / 100, animated: animated)
        } else {
            view.zoomToFit(animated: animated)
        }
        return mediaState(of: tab)
    }

    private static func markdownTab(_ params: MarkdownTabParams) throws -> TaskTab {
        let tab = try fileTab(params)
        guard tab.fileContent == .markdown else { throw ControlError.badParams("tab \(tab.id) isn't a markdown tab") }
        return tab
    }

    private static func fileTab(_ params: MarkdownTabParams) throws -> TaskTab {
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
        guard tab.kind == .file else { throw ControlError.badParams("tab \(tab.id) isn't a file tab") }
        return tab
    }

    private static func mediaState(of tab: TaskTab) -> MarkdownStateResult {
        let document = FileMediaStore.shared.existingDocument(for: tab.id)
        let size = document?.phase.naturalSize
        let isImage = if case .image = document?.phase { true } else { false }
        let zoom = isImage ? document?.savedZoom.onScreen : nil
        let failure: FileMediaFailure? = if case .failed(let failure) = document?.phase { failure } else { nil }
        let player: AVPlayer? = if case .video(let player, _) = document?.phase { player } else { nil }
        return MarkdownStateResult(
            tabID: tab.id,
            taskID: tab.task?.id,
            path: tab.markdownPath ?? "",
            content: FileTabContent.shown(for: tab.markdownPath).rawValue,
            loadState: document?.phase.word ?? "unopened",
            error: failure?.rawValue,
            isDirty: false,
            diskState: MarkdownDocument.DiskState.inSync.rawValue,
            length: 0,
            selection: .init(location: 0, length: 0),
            media: document.map {
                .init(
                    width: size.map { Double($0.width) },
                    height: size.map { Double($0.height) },
                    loadCount: $0.loadCount,
                    position: player?.currentTime().seconds,
                    isPlaying: player.map { $0.timeControlStatus != .paused },
                    zoomPercent: zoom?.percent,
                    isFitted: zoom?.isFitted
                )
            }
        )
    }

    private static func state(of tab: TaskTab, document: MarkdownDocument?) -> MarkdownStateResult {
        let selection = document?.editor.textView.selectedRange() ?? NSRange(location: 0, length: 0)
        var error = document?.diskError
        if case .failed(let message) = document?.loadState { error = message }
        return MarkdownStateResult(
            tabID: tab.id,
            taskID: tab.task?.id,
            path: document?.path ?? tab.markdownPath ?? "",
            content: FileTabContent.markdown.rawValue,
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
