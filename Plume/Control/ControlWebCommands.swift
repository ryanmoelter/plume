#if DEBUG
import Foundation
import SwiftData

/// `taskID` is a task's ID or a substring of its title; without it, the
/// frontmost window's selected task. `beside` names the tab the new one goes
/// beside; without it, the focused pane's.
nonisolated struct WebOpenParams: Decodable, Equatable {
    var url: String
    var taskID: String?
    var beside: UUID?
}

/// Names a web tab by `tabID`, or by a substring of its title; without
/// either, the frontmost window's selected tab.
nonisolated struct WebTabParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
}

nonisolated struct WebStateResult: Encodable, Equatable {
    let tabID: UUID
    let taskID: UUID?
    /// The page's URL, or the saved one for a tab not shown since launch.
    let url: String?
    let title: String?
    /// False until the tab is first shown, which is when its page loads.
    let isOpen: Bool
    let isLoading: Bool
    let canGoBack: Bool
    let canGoForward: Bool
    let error: String?
    /// The tab's latest download since launch, running or ended.
    let lastDownload: WebDownloadState?
    /// What the page asked for that waits on the user's answer.
    let pendingRequest: WebPendingRequestState?
    /// The page's `alert`, `confirm` or `prompt` waiting on the user.
    let pendingDialog: WebDialogState?
}

nonisolated struct WebDialogState: Encodable, Equatable {
    /// `alert`, `confirm` or `prompt`.
    let kind: String
    let host: String
    let message: String
    /// The text a `prompt` started with.
    let defaultText: String?
}

nonisolated struct WebPendingRequestState: Encodable, Equatable {
    /// `openApp` or `download`.
    let kind: String
    /// The app's name, or the file's; nil for a download whose page names no file.
    let name: String?
    /// What an app would open, for `openApp`.
    let target: String?
}

nonisolated struct WebDownloadState: Encodable, Equatable {
    let name: String
    /// Nil until the download finishes, and when it failed.
    let path: String?
    let failed: Bool
    let inProgress: Bool
    /// 0–1 while it runs, nil while its size is unknown.
    let fraction: Double?
}

/// `web.open` and `web.state`.
@MainActor
enum ControlWebCommands {
    static func open(_ params: WebOpenParams) throws -> WebStateResult {
        guard CLICommandHandler.shared.webTabsEnabled() else { throw ControlError.badParams(CLICommandHandler.webTabsOffMessage) }
        guard let url = WebAddress.url(fromTyped: params.url) else { throw ControlError.badParams("not a web address, or one that carries a user name or password") }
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
        guard TaskStore.canAddTab(.web, to: task) else { throw ControlError.badParams("that task takes no web tabs") }
        let tab = TaskStore.openWebTab(url: url, besideTab: params.beside, in: task, context: window.context)
        return state(of: tab)
    }

    static func state(_ params: WebTabParams) throws -> WebStateResult {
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
        guard tab.kind == .web else { throw ControlError.badParams("tab \(tab.id) isn't a web tab") }
        return state(of: tab)
    }

    private static func state(of tab: TaskTab) -> WebStateResult {
        let page = WebTabStore.shared.existingPage(for: tab.id)
        return WebStateResult(
            tabID: tab.id,
            taskID: tab.task?.id,
            url: page?.displayedURL?.absoluteString ?? tab.webURL,
            title: page?.title ?? tab.title,
            isOpen: page != nil,
            isLoading: page?.isLoading ?? false,
            canGoBack: page?.canGoBack ?? false,
            canGoForward: page?.canGoForward ?? false,
            error: page?.loadError,
            lastDownload: page?.lastDownload.map(downloadState),
            pendingRequest: page?.pendingRequest.map { WebPendingRequestState(kind: $0.kind.rawValue, name: $0.name, target: $0.target) },
            pendingDialog: page?.pendingDialog.map {
                WebDialogState(
                    kind: $0.kind.rawValue, host: $0.host, message: $0.message,
                    defaultText: $0.kind == .prompt ? $0.defaultText : nil
                )
            }
        )
    }

    private static func downloadState(_ download: WebDownload) -> WebDownloadState {
        var fraction: Double?
        if case .running(let running) = download.state { fraction = running }
        return WebDownloadState(
            name: download.name,
            path: download.file?.path,
            failed: download.state == .failed,
            inProgress: download.isRunning,
            fraction: fraction
        )
    }
}
#endif
