import Foundation

/// Home's composer as a tab: a `TaskTab` and `WorkTask` that are never
/// inserted into a store.
///
/// `ChatComposer` keys everything it keeps — the draft and its images in
/// `DraftStore`, accepted mentions in `MentionResolver`, the model, effort and
/// permission choices on the tab itself — by this tab, so Home gets all of it
/// without a composer of its own. Its folder is the project Home will start
/// in, which is where mentions look for files and remembered slash commands
/// come from.
@MainActor
final class HomeComposerTab {
    /// Fixed, so the draft `DraftStore` keeps for Home survives a relaunch.
    static let tabID = UUID(uuidString: "5C1E8D7A-0B4F-4E2A-9C3D-6F1A2B3C4D5E")!
    static let shared = HomeComposerTab(id: tabID, model: HomeComposerModel(
        restore: { await restoredDestination(forTab: tabID, drafts: .shared, destinations: .shared) },
        saveDestination: { HomeDestinationStore.shared.save($0) }
    ))

    /// Only a draft keeps the destination it was written for; with none,
    /// Home picks its defaults.
    static func restoredDestination(
        forTab id: UUID, drafts: DraftStore, destinations: HomeDestinationStore
    ) async -> HomeDestination? {
        await drafts.waitForLoad()
        guard drafts.hasDraft(forTab: id) else { return nil }
        return await destinations.restored()
    }

    let task: WorkTask
    let tab: TaskTab
    /// Lives as long as the tab, so a start still in flight when Home
    /// unmounts reports its failure to the composer Home shows next.
    let model: HomeComposerModel

    /// The settings' defaults the tab last took, which tell a choice the user
    /// made in the composer apart from one the settings made.
    private var followedDefaults: LaunchDefaults
    private var lastCaret: (location: Int, text: String)?

    init(id: UUID, settings: AppSettings = .shared, model: HomeComposerModel = HomeComposerModel()) {
        self.model = model
        task = WorkTask(title: "Home", orderIndex: 0)
        tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        tab.id = id
        followedDefaults = LaunchDefaults(settings: settings)
        followedDefaults.apply(to: tab)
    }

    var launchChoices: TabLaunchChoices { TabLaunchChoices(tab) }

    /// Takes the settings' current provider, transport and Codex
    /// collaboration mode, unless the user has chosen others in the composer.
    func followDefaults(of settings: AppSettings = .shared) {
        let defaults = LaunchDefaults(settings: settings)
        guard defaults != followedDefaults, LaunchDefaults(tab: tab) == followedDefaults else { return }
        defaults.apply(to: tab)
        followedDefaults = defaults
    }

    /// Fills Home's destination from `task`, when there is one, and focuses
    /// the composer.
    func compose(from task: WorkTask?) {
        if let task {
            let directories = TabDirectoryStore.shared
            let folder = directories.workspaceSource(in: task)
                .flatMap { directories.currentWorkspace(of: $0).directory }
            model.prefill(fromTaskID: task.id, directory: folder)
        }
        model.requestFocus()
    }

    /// Queues `groupID` and its usual project for Home's next refresh, which
    /// keeps any draft text, and asks the composer for focus.
    func compose(inGroup groupID: UUID) {
        model.startInGroup(groupID)
        model.requestFocus()
    }

    var hasDraft: Bool { DraftStore.shared.hasDraft(forTab: tab.id) }

    func compose(mentioning issue: LinearIssue, drafts: DraftStore = .shared, mentions: MentionResolver = .shared) {
        let text = drafts.draft(forTab: tab.id)
        let location = caretLocation(in: text) ?? text.utf16.count
        let identifier = issue.identifier.uppercased()
        let kind = MentionReference.Kind.linear(identifier: identifier)
        let existingTarget = mentions.cachedResolution(of: kind, tabID: tab.id)?.target
        let token: String
        // A plain mention shares its resolution with every occurrence of the same identifier.
        if let existingTarget, existingTarget != issue.url,
           MentionReference.references(in: text).contains(where: { $0.kind == kind }) {
            token = MentionInsertion.link(label: identifier, target: issue.url)
        } else {
            token = MentionReference.token(for: kind)
            mentions.remember(ResolvedMention(issue), for: kind, tabID: tab.id)
        }
        let edit = MentionInsertion.inserting(token, at: location, in: text)
        drafts.setDraft(edit.text, forTab: tab.id)
        rememberCaret(edit.caretLocation, in: edit.text)
        compose(from: nil)
    }

    func caretLocation(in text: String) -> Int? {
        guard let lastCaret, lastCaret.text == text else { return nil }
        return lastCaret.location
    }

    func rememberCaret(_ location: Int, in text: String) {
        lastCaret = (location, text)
    }

    func setDirectory(_ path: String?) {
        guard tab.workingDirectoryPath != path else { return }
        tab.workingDirectoryPath = path
    }

    /// The draft is already cleared by the composer; its mentions were only
    /// needed to expand it. The model, effort and permission choices go back
    /// to a fresh tab's, so the next start doesn't inherit them; the
    /// provider, transport and Codex collaboration mode stay.
    func didStartTask() {
        MentionResolver.shared.forgetTab(tab.id)
        tab.model = nil
        tab.isModelUserChosen = false
        tab.effort = nil
        tab.isEffortUserChosen = false
        tab.permissionModeRaw = nil
        lastCaret = nil
    }
}

extension HomeComposerTab {
    /// What `TaskStore.createTask` gives a new task's tab from the settings.
    struct LaunchDefaults: Equatable {
        var providerID: String?
        var transportRaw: String?
        var codexCollaborationModeRaw: String

        init(settings: AppSettings) {
            let tab = TaskTab(kind: .agent, orderIndex: 0)
            TaskStore.applyDefaultLaunchSettings(to: tab, from: settings)
            self.init(tab: tab)
        }

        init(tab: TaskTab) {
            providerID = tab.providerID
            transportRaw = tab.transportRaw
            codexCollaborationModeRaw = tab.codexCollaborationModeRaw
        }

        func apply(to tab: TaskTab) {
            tab.providerID = providerID
            tab.transportRaw = transportRaw
            tab.codexCollaborationModeRaw = codexCollaborationModeRaw
        }
    }
}
