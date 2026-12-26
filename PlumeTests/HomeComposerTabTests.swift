import Foundation
import SwiftData
import Testing
@testable import Plume

/// Home's composer runs as a tab that is never in a store. What it sends
/// reaches the new task as the plan's message, with mentions expanded under
/// the tab's ID, its images, and the model, effort and permission choices
/// made on Home's tab, which the new task's tab launches with. Its provider,
/// transport and Codex collaboration mode follow the settings until the user
/// picks others.
@MainActor
struct HomeComposerTabTests {
    private let defaults: UserDefaults
    private let plume = HomeProject(path: "/repos/plume", isRepository: true)

    init() throws {
        defaults = try #require(ScratchDefaults.make(suiteName: "HomeComposerTabTests-\(UUID().uuidString)"))
    }

    // MARK: Identity

    @Test func theTabCarriesTheIDAndIsNeverInAStore() {
        let id = UUID()
        let home = HomeComposerTab(id: id)
        #expect(home.tab.id == id)
        #expect(home.tab.kind == .agent)
        #expect(home.tab.modelContext == nil)
        #expect(home.task.modelContext == nil)
    }

    @Test func theDirectoryIsTheChosenProject() {
        let home = HomeComposerTab(id: UUID())
        home.setDirectory(plume.path)
        #expect(TabDirectoryStore().directory(for: home.tab) == plume.path)
    }

    // MARK: Following the settings

    private func settings() -> AppSettings {
        AppSettings(defaults: defaults, domainName: "", initialAccentPaletteSlot: { nil })
    }

    @Test func theTabStartsOnTheSettingsDefaults() {
        let settings = settings()
        settings.defaultProvider = .codex
        settings.defaultCodexCollaborationMode = .plan
        let home = HomeComposerTab(id: UUID(), settings: settings)
        #expect(home.tab.provider == .codex)
        #expect(home.tab.codexCollaborationMode == .plan)
    }

    @Test func aChangedSettingReachesAnUntouchedTab() {
        let settings = settings()
        settings.defaultProvider = .claudeCode
        let home = HomeComposerTab(id: UUID(), settings: settings)
        settings.defaultProvider = .codex
        settings.defaultCodexCollaborationMode = .plan
        home.followDefaults(of: settings)

        let fresh = TaskTab(kind: .agent, orderIndex: 0)
        TaskStore.applyDefaultLaunchSettings(to: fresh, from: settings)
        #expect(home.tab.provider == .codex)
        #expect(home.tab.codexCollaborationMode == .plan)
        #expect(home.tab.transport == fresh.transport)
    }

    @Test func aProviderPickedInTheComposerOutlivesASettingsChange() {
        let settings = settings()
        settings.defaultProvider = .claudeCode
        let home = HomeComposerTab(id: UUID(), settings: settings)
        home.tab.provider = .codex
        settings.defaultCodexCollaborationMode = .plan
        settings.defaultProvider = .claudeCode
        settings.defaultAgentTransport = .terminal
        home.followDefaults(of: settings)
        #expect(home.tab.provider == .codex)
        #expect(home.tab.codexCollaborationMode == .default)
    }

    @Test func antigravityStartModeFollowsSettingsUntilExplicitlyChosenAndResetsOnStart() throws {
        let settings = settings()
        settings.defaultProvider = .antigravity
        settings.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityPlan.id

        let home = HomeComposerTab(id: UUID(), settings: settings)
        #expect(home.tab.provider == .antigravity)
        #expect(home.tab.permissionModeRaw == nil)

        func resolvedPreset() -> AgentPermissionPreset? {
            ComposerSettings(
                session: nil,
                tab: home.tab,
                defaults: .resolved(task: home.task, settings: settings)
            ).permissionPreset
        }

        // Starts on Plan from settings.
        #expect(resolvedPreset() == .antigravityPlan)

        // Changing the setting updates the untouched Home composer live.
        settings.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityAcceptEdits.id
        #expect(resolvedPreset() == .antigravityAcceptEdits)

        // Picking a mode explicitly in the composer sticks across settings changes.
        ComposerSettings(
            session: nil,
            tab: home.tab,
            defaults: .resolved(task: home.task, settings: settings)
        ).setPermissionPreset(.antigravityPlan)
        settings.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityDefault.id
        #expect(home.tab.permissionModeRaw == AgentPermissionPreset.antigravityPlan.id)
        #expect(resolvedPreset() == .antigravityPlan)

        // Starting a task carries the explicit mode into the new tab, then resets Home to the setting default.
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let plan = HomeTaskPlan(
            groupID: nil,
            workspace: .directory(path: plume.path, repoPath: plume.path),
            message: "Plan this",
            choices: home.launchChoices
        )
        let created = HomeTaskStarter.createTask(
            for: plan, directory: plume.path, in: context, recentFolders: defaults
        )
        let createdTab = try #require(created.orderedTabs.first)
        #expect(createdTab.provider == .antigravity)
        #expect(createdTab.permissionModeRaw == AgentPermissionPreset.antigravityPlan.id)

        home.didStartTask()
        #expect(home.tab.permissionModeRaw == nil)
        #expect(resolvedPreset() == .antigravityDefault)

        // Changing settings after reset reaches Home again, and starting with no explicit pick leaves the new tab unset to inherit settings at launch.
        settings.defaultAntigravityModeRaw = AgentPermissionPreset.antigravityPlan.id
        #expect(resolvedPreset() == .antigravityPlan)
        let defaultPlan = HomeTaskPlan(
            groupID: nil,
            workspace: .directory(path: plume.path, repoPath: plume.path),
            message: "Plan via default",
            choices: home.launchChoices
        )
        let createdFromDefault = HomeTaskStarter.createTask(
            for: defaultPlan, directory: plume.path, in: context, recentFolders: defaults
        )
        let createdFromDefaultTab = try #require(createdFromDefault.orderedTabs.first)
        #expect(createdFromDefaultTab.provider == .antigravity)
        #expect(createdFromDefaultTab.permissionModeRaw == nil)
        #expect(AgentLauncher.resolvedAntigravityModeID(
            tabModeRaw: createdFromDefaultTab.permissionModeRaw,
            resumeSessionID: nil,
            appDefault: settings.defaultAntigravityModePreset
        ) == AgentPermissionPreset.antigravityPlan.id)
    }

    // MARK: Launch choices

    private func choosing(on tab: TaskTab) {
        let settings = ComposerSettings(session: nil, tab: tab, defaults: .init(permissionMode: nil, effort: .medium, model: nil))
        settings.setModel(AgentModel(unrecognizedID: "claude-test-model"))
        settings.setEffort(.high)
        settings.setPermissionMode(.acceptEdits)
    }

    @Test func choicesCarryFromOneTabToAnother() {
        let home = HomeComposerTab(id: UUID())
        choosing(on: home.tab)
        let fresh = TaskTab(kind: .agent, orderIndex: 0)
        home.launchChoices.apply(to: fresh)
        #expect(fresh.modelRaw == "claude-test-model")
        #expect(fresh.isModelUserChosen)
        #expect(fresh.effort == .high)
        #expect(fresh.isEffortUserChosen)
        #expect(fresh.permissionMode == .acceptEdits)
        #expect(fresh.provider == home.tab.provider)
        #expect(fresh.transport == home.tab.transport)
        #expect(TabLaunchChoices(fresh) == home.launchChoices)
    }

    @Test func aStartResetsModelEffortAndPermissionButKeepsTheProvider() {
        let settings = settings()
        let home = HomeComposerTab(id: UUID(), settings: settings)
        home.tab.provider = .codex
        home.tab.codexCollaborationMode = .plan
        choosing(on: home.tab)
        let fresh = HomeComposerTab(id: UUID(), settings: settings)
        fresh.tab.provider = .codex
        fresh.tab.codexCollaborationMode = .plan
        let sent = home.launchChoices

        home.didStartTask()

        #expect(sent.modelRaw == "claude-test-model")
        #expect(home.launchChoices == fresh.launchChoices)
        #expect(home.tab.provider == .codex)
        #expect(home.tab.codexCollaborationMode == .plan)
    }

    // MARK: Send

    private func resolver() -> MentionResolver {
        MentionResolver(dependencies: .init(
            linearIssue: { _ in nil },
            lookUpLinear: { _ in },
            pullRequest: { _, _ in nil },
            fileIsDirectory: { _ in nil },
            homeDirectory: "/Users/test"
        ))
    }

    private func makeIssue(in workspace: String) -> LinearIssue {
        LinearIssue(
            identifier: "DROID-1", title: "Fix the upload", url: "https://linear.app/\(workspace)/issue/DROID-1",
            stateName: "Todo", stateType: .unstarted, stateColor: "#ffffff", assigneeName: nil, teamKey: "DROID"
        )
    }

    @Test func startingFromAnIssueInsertsAtTheCaretAndPreservesTheDraft() {
        let home = HomeComposerTab(id: UUID())
        let drafts = DraftStore()
        let mentions = resolver()
        let issue = makeIssue(in: "selected")
        let image = ChatImage(mediaType: "image/png", base64: "AA==")
        let leading = "🪶 Fix "
        let text = leading + "after release"
        drafts.setDraft(text, forTab: home.tab.id)
        drafts.attach([image], toTab: home.tab.id)
        home.rememberCaret(leading.utf16.count, in: text)

        home.compose(mentioning: issue, drafts: drafts, mentions: mentions)

        let draft = drafts.draft(forTab: home.tab.id)
        #expect(draft == "🪶 Fix @DROID-1 after release")
        #expect(home.caretLocation(in: draft) == "🪶 Fix @DROID-1 ".utf16.count)
        #expect(home.model.focusRequests == 1)
        #expect(drafts.attachments(forTab: home.tab.id) == [image])
        #expect(mentions.expandingReferences(in: draft, tabID: home.tab.id) == "🪶 Fix [DROID-1](\(issue.url)) after release")
    }

    @Test(arguments: ["[the docs](https://example.com)", "https://example.com", "`tool --flag`"])
    func startingFromAnIssueInsertsAfterInlineMarkup(_ markup: String) {
        let home = HomeComposerTab(id: UUID())
        let drafts = DraftStore()
        let mentions = resolver()
        let issue = makeIssue(in: "selected")
        let text = "Use \(markup) first"
        drafts.setDraft(text, forTab: home.tab.id)
        home.rememberCaret("Use ".utf16.count + markup.utf16.count / 2, in: text)

        home.compose(mentioning: issue, drafts: drafts, mentions: mentions)

        let draft = drafts.draft(forTab: home.tab.id)
        #expect(draft == "Use \(markup) @DROID-1 first")
        #expect(home.caretLocation(in: draft) == "Use \(markup) @DROID-1 ".utf16.count)
        #expect(mentions.expandingReferences(in: draft, tabID: home.tab.id) == "Use \(markup) [DROID-1](\(issue.url)) first")
    }

    @Test(arguments: [#"Read @"My "#, #"Read @"My Notes.md""#])
    func startingFromAnIssuePreservesAQuotedFileMention(_ beforeCaret: String) {
        let home = HomeComposerTab(id: UUID())
        let drafts = DraftStore()
        let mentions = resolver()
        let issue = makeIssue(in: "selected")
        let text = #"Read @"My Notes.md" first"#
        drafts.setDraft(text, forTab: home.tab.id)
        home.rememberCaret(beforeCaret.utf16.count, in: text)
        mentions.remember(
            ResolvedMention(target: "My Notes.md", title: nil, state: .file(isDirectory: false)),
            for: .file(path: "My Notes.md", isDirectory: false),
            tabID: home.tab.id
        )

        home.compose(mentioning: issue, drafts: drafts, mentions: mentions)

        let draft = drafts.draft(forTab: home.tab.id)
        #expect(draft == #"Read @"My Notes.md" @DROID-1 first"#)
        #expect(home.caretLocation(in: draft) == #"Read @"My Notes.md" @DROID-1 "#.utf16.count)
        #expect(mentions.expandingReferences(in: draft, tabID: home.tab.id) == "Read [My Notes.md](<My Notes.md>) [DROID-1](\(issue.url)) first")
    }

    @Test(arguments: ["", "\n```\nNext paragraph"])
    func startingFromAnIssueInsertsOnItsOwnLineBeforeACodeBlock(_ suffix: String) {
        let home = HomeComposerTab(id: UUID())
        let drafts = DraftStore()
        let mentions = resolver()
        let issue = makeIssue(in: "selected")
        let code = "```sh\ntool --flag" + suffix
        let text = "Run this\n" + code
        drafts.setDraft(text, forTab: home.tab.id)
        home.rememberCaret("Run this\n```sh\ntool".utf16.count, in: text)

        home.compose(mentioning: issue, drafts: drafts, mentions: mentions)

        let draft = drafts.draft(forTab: home.tab.id)
        #expect(draft == "Run this\n@DROID-1 \n" + code)
        #expect(home.caretLocation(in: draft) == "Run this\n@DROID-1 ".utf16.count)
        #expect(mentions.expandingReferences(in: draft, tabID: home.tab.id) == "Run this\n[DROID-1](\(issue.url)) \n" + code)
    }

    @Test func startingFromAnotherWorkspacePreservesAnExistingMentionWithTheSameIdentifier() {
        let home = HomeComposerTab(id: UUID())
        let drafts = DraftStore()
        let mentions = resolver()
        let first = makeIssue(in: "first")
        let second = makeIssue(in: "second")
        drafts.setDraft("Compare", forTab: home.tab.id)

        home.compose(mentioning: first, drafts: drafts, mentions: mentions)
        home.compose(mentioning: second, drafts: drafts, mentions: mentions)

        let draft = drafts.draft(forTab: home.tab.id)
        #expect(draft == "Compare @DROID-1 [DROID-1](\(second.url)) ")
        #expect(mentions.expandingReferences(in: draft, tabID: home.tab.id) == "Compare [DROID-1](\(first.url)) [DROID-1](\(second.url)) ")
        #expect(home.caretLocation(in: draft) == draft.utf16.count)
    }

    @Test func theSendCarriesExpandedTextImagesAndChoicesIntoThePlan() throws {
        let home = HomeComposerTab(id: UUID())
        choosing(on: home.tab)
        let mentions = resolver()
        mentions.remember(
            ResolvedMention(target: "https://linear.app/acme/issue/DROID-1", title: nil, state: .file(isDirectory: false)),
            for: .linear(identifier: "DROID-1"),
            tabID: home.tab.id
        )
        let typed = "Fix @DROID-1 now"
        let image = ChatImage(mediaType: "image/png", base64: "iVBORw0KGgo=")
        let message = ComposerHandOff.Message(
            typedText: typed,
            blocks: [.text(mentions.expandingReferences(in: typed, tabID: home.tab.id)), .image(image)]
        )
        let catalog = HomeDestinationCatalog(projects: [plume])
        let destination = HomeDestination(groupID: nil, projectPath: plume.path, workspace: .newWorktree)

        let plan = try #require(catalog.plan(
            for: destination, sending: message, choices: home.launchChoices,
            branchPrefix: "ryanm/", branchSuffix: "beef"
        ))

        #expect(plan.message == "Fix [DROID-1](https://linear.app/acme/issue/DROID-1) now")
        #expect(plan.images == [image])
        #expect(plan.choices == home.launchChoices)
        #expect(plan.choices?.modelRaw == "claude-test-model")
        #expect(plan.workspace == .newWorktree(repository: plume.path, branch: "ryanm/fix-droid-1-now-beef"))
        #expect(plan.blocks == [.text(plan.message), .image(image)])
    }

    @Test func anImageAloneIsWorthAPlan() {
        let catalog = HomeDestinationCatalog(projects: [plume])
        let destination = HomeDestination(groupID: nil, projectPath: plume.path, workspace: .projectFolder)
        let message = ComposerHandOff.Message(
            typedText: "", blocks: [.text(""), .image(ChatImage(mediaType: "image/png", base64: "AA=="))]
        )
        #expect(catalog.plan(for: destination, sending: message, choices: nil, branchPrefix: "") != nil)
    }

    @Test func theNewTaskTabLaunchesWithThePlansChoices() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let home = HomeComposerTab(id: UUID())
        choosing(on: home.tab)
        let plan = HomeTaskPlan(
            groupID: nil,
            workspace: .directory(path: plume.path, repoPath: plume.path),
            message: "Hi",
            choices: home.launchChoices
        )
        let task = HomeTaskStarter.createTask(
            for: plan, directory: plume.path, in: context, recentFolders: defaults
        )
        let tab = try #require(task.orderedTabs.first)
        #expect(TabLaunchChoices(tab) == home.launchChoices)
        #expect(tab.id != home.tab.id)
    }
}
