import AppKit
import SwiftUI

struct NewTaskActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct NewTerminalTaskActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct ShowArchiveActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct ShowImportActionKey: FocusedValueKey {
    typealias Value = (ImportSource) -> Void
}

struct ShowHomeActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct SearchConversationsActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

/// Moves the sidebar selection by `offset` tasks, following sidebar order.
/// Unlike `TaskCommands`, this stays available with nothing selected, so it
/// can select the first task the same way an arrow key does.
struct SelectAdjacentTaskKey: FocusedValueKey {
    typealias Value = (Int) -> Void
}

/// Actions the menu bar performs on the selected task. Nil when nothing is
/// selected, which disables the whole Task menu.
struct TaskCommands {
    /// Nil where tabs can't be added, as in the Reviews surface.
    let addTab: ((TabKind) -> Void)?
    let selectTab: (Int) -> Void
    let cycleTab: (Int) -> Void
    /// Returns whether it handled the close, so ⌘W can fall back to closing
    /// the window when it did not. A task with no tabs is deleted instead.
    let closeSelectedTab: () -> Bool
    let archiveSelectedTask: (() -> Void)?
    /// Nil when the selected tab has no stored session to discard.
    let startFreshSelectedTab: (() -> Void)?
    let isSplit: Bool
    /// Closes the split, or moves the focused tab into a new right pane. Nil
    /// when neither can happen.
    let toggleSplit: (() -> Void)?
    /// Nil when not split.
    let focusOtherPane: (() -> Void)?
    /// The Review lab, carried here because a `Commands` body re-evaluates
    /// for a changed focused value and never for a changed `@Observable`.
    let isReviewEnabled: Bool
    let isIssuesEnabled: Bool
    /// The Web tabs lab.
    let isWebTabsEnabled: Bool
    let promptOpenPullRequest: () -> Void
    /// Nil unless the selected tab shows a pull request.
    let showPullRequestMode: ((ReviewMode) -> Void)?
    /// Nil where tabs can't be added.
    let openFile: (() -> Void)?
    /// Nil unless the selected tab is a markdown tab that needs saving.
    let saveSelectedTab: (() -> Void)?
}

struct TaskCommandsKey: FocusedValueKey {
    typealias Value = TaskCommands
}

/// Send-now in the focused chat tab's composer. Nil unless that tab is a
/// headless one that supports Send Now and has something to send.
struct SendNowActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct ModelCycleCommandsKey: FocusedValueKey {
    typealias Value = ModelCycleCommands
}

extension FocusedValues {
    var newTaskAction: (() -> Void)? {
        get { self[NewTaskActionKey.self] }
        set { self[NewTaskActionKey.self] = newValue }
    }

    var newTerminalTaskAction: (() -> Void)? {
        get { self[NewTerminalTaskActionKey.self] }
        set { self[NewTerminalTaskActionKey.self] = newValue }
    }

    var showArchiveAction: (() -> Void)? {
        get { self[ShowArchiveActionKey.self] }
        set { self[ShowArchiveActionKey.self] = newValue }
    }

    var showImportAction: ((ImportSource) -> Void)? {
        get { self[ShowImportActionKey.self] }
        set { self[ShowImportActionKey.self] = newValue }
    }

    var showHomeAction: (() -> Void)? {
        get { self[ShowHomeActionKey.self] }
        set { self[ShowHomeActionKey.self] = newValue }
    }

    var searchConversationsAction: (() -> Void)? {
        get { self[SearchConversationsActionKey.self] }
        set { self[SearchConversationsActionKey.self] = newValue }
    }

    var selectAdjacentTask: ((Int) -> Void)? {
        get { self[SelectAdjacentTaskKey.self] }
        set { self[SelectAdjacentTaskKey.self] = newValue }
    }

    var taskCommands: TaskCommands? {
        get { self[TaskCommandsKey.self] }
        set { self[TaskCommandsKey.self] = newValue }
    }

    var modelCycleCommands: ModelCycleCommands? {
        get { self[ModelCycleCommandsKey.self] }
        set { self[ModelCycleCommandsKey.self] = newValue }
    }

    var sendNowAction: (() -> Void)? {
        get { self[SendNowActionKey.self] }
        set { self[SendNowActionKey.self] = newValue }
    }
}

/// Every keyboard shortcut `PlumeCommands` binds, in one place.
///
/// The menu items below take their chords from here, and
/// `TerminalShortcutMonitor` claims the chords in `all` back when a terminal
/// surface holds focus. The find chords stay out of `all`, so a focused
/// terminal keeps ⌘F and ⌘G for its own search; `reserved` lists them.
/// Adding a shortcut means adding it here and using it in the button — there
/// is no second list to update.
enum PlumeShortcuts {
    static let showArchive = MenuShortcut("a", modifiers: [.command, .shift])
    static let closeTab = MenuShortcut("w")
    static let archiveTask = MenuShortcut("a", modifiers: [.command, .control])
    /// Not ⇧⌘\, which is AppKit's Show All Tabs.
    static let toggleSplit = MenuShortcut("\\")
    static let focusOtherPane = MenuShortcut("\\", modifiers: [.command, .option])
    /// ⌘1 through ⌘9, selecting a tab by position.
    static let selectTab: [MenuShortcut] = (1...9).map { MenuShortcut(Character("\($0)")) }

    nonisolated static let findInChat = MenuShortcut("f")
    nonisolated static let findNext = MenuShortcut("g")
    nonisolated static let findPrevious = MenuShortcut("g", modifiers: [.command, .shift])

    static let newReviewTab = MenuShortcut("r", modifiers: [.command, .option])
    static let toggleReviewPane = MenuShortcut("0", modifiers: [.command, .option])
    static let save = MenuShortcut("s")
    /// Claimed from terminals too, so a terminal program never sees ⌘O.
    static let open = MenuShortcut("o")

    /// Chords no action may take: the find chords stay out of `all` so a
    /// terminal keeps them, but a rebind onto one would silently shadow them.
    nonisolated static let reserved: [MenuShortcut] = [findInChat, findNext, findPrevious]

    private static let fixed: [MenuShortcut] = [
        showArchive, closeTab, archiveTask, toggleSplit, focusOtherPane, newReviewTab, toggleReviewPane,
        save, open,
    ] + selectTab

    static var all: [MenuShortcut] {
        all(with: AppSettings.shared.shortcutBindings)
    }

    static func all(with bindings: ShortcutBindings) -> [MenuShortcut] {
        fixed + bindings.all
    }
}

struct PlumeCommands: Commands {
    @FocusedValue(\.newTaskAction) private var newTask
    @FocusedValue(\.newTerminalTaskAction) private var newTerminalTask
    @FocusedValue(\.showArchiveAction) private var showArchive
    @FocusedValue(\.showHomeAction) private var showHome
    @FocusedValue(\.searchConversationsAction) private var searchConversations
    @FocusedValue(\.showImportAction) private var showImport
    @FocusedValue(\.taskCommands) private var task
    @FocusedValue(\.selectAdjacentTask) private var selectAdjacentTask
    @FocusedValue(\.sendNowAction) private var sendNow
    @FocusedValue(\.modelCycleCommands) private var modelCycle
    @FocusedValue(\.chatFindCommands) private var chatFind
    @FocusedValue(\.webPageCommands) private var web

    /// The chord this menu is *built* with. SwiftUI never re-evaluates a
    /// `Commands` body for a changed binding, so `ShortcutMenuApplier` writes
    /// later rebinds straight onto the built item.
    private func shortcut(for action: ShortcutAction) -> MenuShortcut? {
        AppSettings.shared.shortcutBindings[action]
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(ShortcutAction.newTask.label) { newTask?() }
                .keyboardShortcut(shortcut(for: .newTask))
                .plumeID(AccessibilityID.newTaskCommand)
                .disabled(newTask == nil)

            Button(ShortcutAction.newTerminalTask.label) { newTerminalTask?() }
                .keyboardShortcut(shortcut(for: .newTerminalTask))
                .plumeID(AccessibilityID.newTerminalTaskCommand)
                .disabled(newTerminalTask == nil)

            Button(ShortcutAction.newAgentTab.label) { task?.addTab?(.agent) }
                .keyboardShortcut(shortcut(for: .newAgentTab))
                .disabled(task?.addTab == nil)

            Button(ShortcutAction.newTerminalTab.label) { task?.addTab?(.terminal) }
                .keyboardShortcut(shortcut(for: .newTerminalTab))
                .disabled(task?.addTab == nil)

            Button("New Device Tab") { task?.addTab?(.device) }
                .plumeID(AccessibilityID.newAndroidDeviceTabCommand)
                .disabled(task?.addTab == nil)

            if task?.isWebTabsEnabled == true {
                Button("New Web Tab") { task?.addTab?(.web) }
                    .plumeID(AccessibilityID.newWebTabCommand)
                    .disabled(task?.addTab == nil)
            }

            Divider()

            Button("Open…") { task?.openFile?() }
                .keyboardShortcut(PlumeShortcuts.open)
                .plumeID(AccessibilityID.openMarkdownCommand)
                .disabled(task?.openFile == nil)
        }

        // A terminal keeps these chords; see `PlumeShortcuts`.
        CommandGroup(after: .pasteboard) {
            Divider()
            Menu("Find") {
                Button("Find…") { chatFind?.open() }
                    .keyboardShortcut(PlumeShortcuts.findInChat)
                    .disabled(chatFind == nil)
                Button("Find Next") { chatFind?.next() }
                    .keyboardShortcut(PlumeShortcuts.findNext)
                    .disabled(chatFind == nil)
                Button("Find Previous") { chatFind?.previous() }
                    .keyboardShortcut(PlumeShortcuts.findPrevious)
                    .disabled(chatFind == nil)
                Divider()
                Button(ShortcutAction.searchConversations.label) { searchConversations?() }
                    .keyboardShortcut(shortcut(for: .searchConversations))
                    .disabled(searchConversations == nil)
            }
        }

        CommandGroup(after: .importExport) {
            Menu("Import Conversations…", systemImage: "square.and.arrow.down") {
                ImportSourceMenuItems { showImport?($0) }
                    .disabled(showImport == nil)
            }
        }

        // No `@FocusedValue`/`disabled`: a `Commands` body never re-evaluates
        // for a changed `@Observable`, so a stale enabled state would stick.
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { UpdateController.shared.checkForUpdates() }
        }

        CommandGroup(after: .toolbar) {
            Button(ShortcutAction.showHome.label) { showHome?() }
                .keyboardShortcut(shortcut(for: .showHome))
                .disabled(showHome == nil)

            Button("Show Archive…") { showArchive?() }
                .keyboardShortcut(PlumeShortcuts.showArchive)
                .disabled(showArchive == nil)
        }

        // Replaces rather than inserts after: `.saveItem` is where AppKit's
        // own "Close Window" lives, and two items sharing ⌘W leaves AppKit's
        // in charge. This item covers both cases itself — closing the
        // selected tab when there is one, the window otherwise — so it
        // never needs to be disabled.
        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") {
                if task?.closeSelectedTab() != true {
                    NSApp.keyWindow?.performClose(nil)
                }
            }
            .keyboardShortcut(PlumeShortcuts.closeTab)

            Button("Save") { task?.saveSelectedTab?() }
                .keyboardShortcut(PlumeShortcuts.save)
                .plumeID(AccessibilityID.saveCommand)
                .disabled(task?.saveSelectedTab == nil)

            Button("Archive Task") { task?.archiveSelectedTask?() }
                .keyboardShortcut(PlumeShortcuts.archiveTask)
                .disabled(task?.archiveSelectedTask == nil)
        }

        CommandMenu("Tab") {
            Button("Next Tab") { task?.cycleTab(1) }
                .keyboardShortcut(shortcut(for: .nextTab))
                .disabled(task == nil)
            Button("Previous Tab") { task?.cycleTab(-1) }
                .keyboardShortcut(shortcut(for: .previousTab))
                .disabled(task == nil)

            Divider()

            Button("Next Task") { selectAdjacentTask?(1) }
                .keyboardShortcut(shortcut(for: .nextTask))
                .disabled(selectAdjacentTask == nil)
            Button("Previous Task") { selectAdjacentTask?(-1) }
                .keyboardShortcut(shortcut(for: .previousTask))
                .disabled(selectAdjacentTask == nil)

            Divider()

            Button(task?.isSplit == true ? "Close Split" : "Split Right") { task?.toggleSplit?() }
                .keyboardShortcut(PlumeShortcuts.toggleSplit)
                .disabled(task?.toggleSplit == nil)
            Button("Focus Other Pane") { task?.focusOtherPane?() }
                .keyboardShortcut(PlumeShortcuts.focusOtherPane)
                .disabled(task?.focusOtherPane == nil)

            Divider()

            ForEach(Array(PlumeShortcuts.selectTab.enumerated()), id: \.offset) { index, shortcut in
                Button("Tab \(index + 1)") { task?.selectTab(index) }
                    .keyboardShortcut(shortcut)
                    .disabled(task == nil)
            }

            Divider()

            Button("Start Fresh Conversation…") { task?.startFreshSelectedTab?() }
                .disabled(task?.startFreshSelectedTab == nil)

            Divider()

            Button("Send Now") { sendNow?() }
                .keyboardShortcut(shortcut(for: .sendNow))
                .disabled(sendNow == nil)

            Button("Next Model") { modelCycle?.nextModel?() }
                .keyboardShortcut(shortcut(for: .nextModel))
                .plumeID(AccessibilityID.nextModelCommand)
                .disabled(modelCycle?.nextModel == nil)
            Button("Next Provider") { modelCycle?.nextProvider?() }
                .keyboardShortcut(shortcut(for: .nextProvider))
                .plumeID(AccessibilityID.nextProviderCommand)
                .disabled(modelCycle?.nextProvider == nil)

            if task?.isIssuesEnabled == true {
                Button("New Issues Tab") {
                    guard AppSettings.shared.labsIssuesEnabled else { return }
                    task?.addTab?(.issueQueue)
                }
                .plumeID("new-issues-tab-command")
            }

            if task?.isWebTabsEnabled == true {
                Divider()

                // Disabled unless a web tab is focused, so the chord falls
                // through to whatever has focus; terminals never give these up.
                Button(ShortcutAction.openLocation.label) { web?.openLocation() }
                    .keyboardShortcut(shortcut(for: .openLocation))
                    .plumeID(AccessibilityID.webOpenLocationCommand)
                    .disabled(web == nil)
                Button(ShortcutAction.reloadPage.label) { web?.reload() }
                    .keyboardShortcut(shortcut(for: .reloadPage))
                    .plumeID(AccessibilityID.webReloadCommand)
                    .disabled(web?.state.canReload != true)
                Button(ShortcutAction.stopLoading.label) { web?.stop() }
                    .keyboardShortcut(shortcut(for: .stopLoading))
                    .plumeID(AccessibilityID.webStopCommand)
                    .disabled(web?.state.canStop != true)
                Button(ShortcutAction.goBack.label) { web?.goBack() }
                    .keyboardShortcut(shortcut(for: .goBack))
                    .plumeID(AccessibilityID.webBackCommand)
                    .disabled(web?.state.canGoBack != true)
                Button(ShortcutAction.goForward.label) { web?.goForward() }
                    .keyboardShortcut(shortcut(for: .goForward))
                    .plumeID(AccessibilityID.webForwardCommand)
                    .disabled(web?.state.canGoForward != true)
            }

            if task?.isReviewEnabled == true {
                Divider()

                Button("New Review Tab") {
                    guard AppSettings.shared.labsReviewEnabled else { return }
                    task?.addTab?(.review)
                    ReviewPaneVisibility.shared.isShown = false
                }
                    .keyboardShortcut(PlumeShortcuts.newReviewTab)
                    .plumeID(AccessibilityID.newReviewTabCommand)
                    .disabled(task?.addTab == nil)
                Button("Open Pull Request…") {
                    guard AppSettings.shared.labsReviewEnabled else { return }
                    task?.promptOpenPullRequest()
                }
                    .plumeID(AccessibilityID.openPRCommand)
                Button("Show Overview") { task?.showPullRequestMode?(.overview) }
                    .plumeID(AccessibilityID.prShowOverviewCommand)
                    .disabled(task?.showPullRequestMode == nil)
                Button("Show Files") { task?.showPullRequestMode?(.files) }
                    .plumeID(AccessibilityID.prShowFilesCommand)
                    .disabled(task?.showPullRequestMode == nil)
                Button("Toggle Review Pane") {
                    guard AppSettings.shared.labsReviewEnabled else { return }
                    ReviewPaneVisibility.shared.isShown.toggle()
                }
                    .keyboardShortcut(PlumeShortcuts.toggleReviewPane)
                    .plumeID(AccessibilityID.toggleReviewPaneCommand)
            }
        }
    }
}
