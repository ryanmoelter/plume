import Foundation
import Testing
@testable import Plume

/// Home's project list re-resolves every folder on each refresh, so a folder
/// deleted or made a repository since the last one shows as it is now, and a
/// folder added from the open panel joins the same list.
@MainActor
struct HomeComposerModelTests {
    /// Stands in for `git`: what each folder resolves to right now.
    private final class Disk: @unchecked Sendable {
        var projects: [String: HomeProject] = [:]
        var worktrees: [GitWorktree] = []

        func resolve(_ paths: [String]) -> [String: HomeProject?] {
            Dictionary(uniqueKeysWithValues: paths.map { ($0, projects[$0]) })
        }
    }

    private let disk = Disk()

    private func model() -> HomeComposerModel {
        HomeComposerModel(
            resolve: { [disk] in disk.resolve($0) },
            configuredFolders: { [] },
            listWorktrees: { [disk] _ in (disk.worktrees, "main") }
        )
    }

    private func inputs(paths: [String]) -> HomeComposerInputs {
        HomeComposerInputs(groups: [], tasks: paths.map { path in
            .init(id: UUID(), groupID: nil, path: path, workspaceKindRaw: "", createdAt: Date())
        })
    }

    @Test func aDeletedFolderLeavesTheList() async {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let model = model()
        let inputs = inputs(paths: ["/repos/plume", "/docs/notes"])
        await model.refresh(inputs, recentTaskID: nil)
        #expect(model.catalog.projects.map(\.path) == ["/docs/notes", "/repos/plume"])

        disk.projects["/docs/notes"] = nil
        await model.refresh(inputs, recentTaskID: nil)
        #expect(model.catalog.projects.map(\.path) == ["/repos/plume"])
    }

    @Test func aFolderMadeARepositoryOffersWorktrees() async {
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let model = model()
        let inputs = inputs(paths: ["/docs/notes"])
        await model.refresh(inputs, recentTaskID: nil)
        #expect(model.catalog.project(at: "/docs/notes")?.isRepository == false)

        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: true)
        await model.refresh(inputs, recentTaskID: nil)
        #expect(model.catalog.project(at: "/docs/notes")?.isRepository == true)
    }

    @Test func anAddedFolderJoinsTheListAndIsChosen() async {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let model = model()
        await model.refresh(inputs(paths: ["/repos/plume"]), recentTaskID: nil)

        await model.addFolder("/docs/notes")
        #expect(model.catalog.projects.map(\.path) == ["/docs/notes", "/repos/plume"])
        #expect(model.destination.projectPath == "/docs/notes")
    }

    // MARK: Subfolder

    private func plumeModel() async -> HomeComposerModel {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        let model = model()
        await model.refresh(inputs(paths: ["/repos/plume"]), recentTaskID: nil)
        return model
    }

    /// Where the plan's task runs once its checkout is known, with every
    /// subfolder treated as present.
    private func workingDirectory(_ model: HomeComposerModel, checkout: String) throws -> String {
        let message = ComposerHandOff.Message(typedText: "Fix it", blocks: [.text("Fix it")])
        let plan = try #require(
            model.catalog.plan(for: model.destination, sending: message, choices: nil, branchPrefix: "")
        )
        return plan.workingDirectory(inCheckout: checkout, isDirectory: { _ in true })
    }

    @Test func theProjectRootRunsInTheCheckout() async throws {
        let model = await plumeModel()
        #expect(model.subfolderTitle == ProjectSubfolder.rootTitle)
        let directory = try workingDirectory(model, checkout: "/repos/plume")
        #expect(directory == "/repos/plume")
    }

    @Test func aSubfolderRunsInsideTheProject() async throws {
        let model = await plumeModel()
        model.chooseWorkspace(.projectFolder)
        model.chooseSubfolder("Android")
        #expect(model.subfolderTitle == "Android")
        let directory = try workingDirectory(model, checkout: "/repos/plume")
        #expect(directory == "/repos/plume/Android")
    }

    @Test func aSubfolderRunsInsideTheNewWorktree() async throws {
        let model = await plumeModel()
        model.chooseSubfolder("Android/app")
        model.chooseWorkspace(.newWorktree)
        let worktree = "/repos/plume/.plume/worktrees/fix-it"
        let directory = try workingDirectory(model, checkout: worktree)
        #expect(directory == "\(worktree)/Android/app")
    }

    @Test func aSubfolderMissingFromTheCheckoutFallsBackToItsRoot() async throws {
        let model = await plumeModel()
        model.chooseSubfolder("Android")
        let message = ComposerHandOff.Message(typedText: "Fix it", blocks: [.text("Fix it")])
        let plan = try #require(
            model.catalog.plan(for: model.destination, sending: message, choices: nil, branchPrefix: "")
        )
        #expect(plan.workingDirectory(inCheckout: "/wt/x", isDirectory: { _ in false }) == "/wt/x")
    }

    @Test func choosingAnotherProjectResetsTheSubfolder() async {
        disk.projects["/repos/other"] = HomeProject(path: "/repos/other", isRepository: true)
        let model = await plumeModel()
        await model.addFolder("/repos/other")
        model.chooseProject("/repos/plume")
        model.chooseSubfolder("Android")
        model.chooseProject("/repos/other")
        #expect(model.destination.subfolder == nil)
    }

    @Test func aPlainFolderOffersNoSubfolder() async {
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let model = model()
        await model.refresh(inputs(paths: ["/docs/notes"]), recentTaskID: nil)
        model.chooseSubfolder("drafts")
        #expect(!model.offersSubfolders)
        #expect(model.destination.subfolder == nil)
    }

    @Test func aFolderAddedThenDeletedLeavesTheList() async {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let model = model()
        let inputs = inputs(paths: ["/repos/plume"])
        await model.refresh(inputs, recentTaskID: nil)
        await model.addFolder("/docs/notes")

        disk.projects["/docs/notes"] = nil
        await model.refresh(inputs, recentTaskID: nil)
        #expect(model.catalog.projects.map(\.path) == ["/repos/plume"])
    }

    @Test func aPrefillPicksTheTasksProjectOverTheRecentOne() async {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let groupA = HomeDestinationCatalog.GroupOption(id: UUID(), name: "A", tintRaw: nil, iconName: nil)
        let groupB = HomeDestinationCatalog.GroupOption(id: UUID(), name: "B", tintRaw: nil, iconName: nil)
        let plume = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: groupA.id, path: "/repos/plume", workspaceKindRaw: "", createdAt: Date()
        )
        let notes = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: groupB.id, path: "/docs/notes", workspaceKindRaw: "", createdAt: Date()
        )
        let model = model()
        model.prefill(fromTaskID: plume.id, directory: nil)
        await model.refresh(
            HomeComposerInputs(groups: [groupA, groupB], tasks: [plume, notes]), recentTaskID: notes.id
        )
        #expect(model.destination.groupID == groupA.id)
        #expect(model.destination.projectPath == "/repos/plume")
    }

    private static let fixDirectory = "/repos/plume/.plume/worktrees/fix"
    private static let fix = HomeWorkspaceChoice.worktree(path: fixDirectory, branch: "ryanm/fix")

    private func prefilledModel() -> (HomeComposerModel, HomeComposerInputs, UUID) {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.worktrees = [
            GitWorktree(path: "/repos/plume", branch: "main", isMain: true),
            GitWorktree(path: Self.fixDirectory, branch: "ryanm/fix", isMain: false),
        ]
        let task = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: nil, path: "/repos/plume", workspaceKindRaw: "", createdAt: Date()
        )
        return (model(), HomeComposerInputs(groups: [], tasks: [task]), task.id)
    }

    @Test func aPrefillAfterTheListingLoadedSelectsTheWorktree() async {
        let (model, inputs, taskID) = prefilledModel()
        await model.refresh(inputs, recentTaskID: nil)
        await model.loadWorktrees()
        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        await model.refresh(inputs, recentTaskID: nil)
        await model.loadWorktrees()
        #expect(model.destination.workspace == Self.fix)
    }

    @Test func aPrefillBeforeTheListingLoadsSelectsTheWorktree() async {
        let (model, inputs, taskID) = prefilledModel()
        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        await model.refresh(inputs, recentTaskID: nil)
        await model.loadWorktrees()
        #expect(model.destination.workspace == Self.fix)
    }

    @Test func aPrefillDropsTheCachedListingSoTheFreshOneApplies() async {
        let (model, inputs, taskID) = prefilledModel()
        let allWorktrees = disk.worktrees
        disk.worktrees = [allWorktrees[0]]
        await model.refresh(inputs, recentTaskID: nil)
        await model.loadWorktrees()

        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        await model.refresh(inputs, recentTaskID: nil)
        disk.worktrees = allWorktrees
        await model.loadWorktrees()
        #expect(model.destination.workspace == Self.fix)
    }

    @Test func choosingAWorkspaceBeforeTheListingLoadsBeatsThePrefill() async {
        let (model, inputs, taskID) = prefilledModel()
        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        await model.refresh(inputs, recentTaskID: nil)
        model.chooseWorkspace(.newWorktree)
        await model.loadWorktrees()
        #expect(model.destination.workspace == .newWorktree)
    }

    /// A superseded refresh can't be simulated through the `resolve` seam, so
    /// this checks the prefill waits for a publishing refresh.
    @Test func aPrefillWaitsForARefreshThatPublishes() async {
        let (model, inputs, taskID) = prefilledModel()
        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        let refresh = Task { await model.refresh(inputs, recentTaskID: nil) }
        refresh.cancel()
        await refresh.value
        await model.refresh(inputs, recentTaskID: nil)
        await model.loadWorktrees()
        #expect(model.destination.workspace == Self.fix)
    }

    @Test func discardingAPrefillRestoresTheRecentTaskDefaults() async {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        let plume = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: nil, path: "/repos/plume", workspaceKindRaw: "", createdAt: Date()
        )
        let notes = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: nil, path: "/docs/notes", workspaceKindRaw: "", createdAt: Date()
        )
        let model = model()
        model.prefill(fromTaskID: plume.id, directory: nil)
        model.discardPrefill()
        await model.refresh(HomeComposerInputs(groups: [], tasks: [plume, notes]), recentTaskID: notes.id)
        #expect(model.destination.projectPath == "/docs/notes")
    }

    @Test func choosingAProjectDropsThePrefilledDirectory() async {
        let (model, inputs, taskID) = prefilledModel()
        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        await model.refresh(inputs, recentTaskID: nil)
        model.chooseProject("/repos/plume")
        await model.loadWorktrees()
        #expect(model.destination.workspace == .projectFolder)
    }

    // MARK: Entering Home

    private struct Fixture {
        let groupA = HomeDestinationCatalog.GroupOption(id: UUID(), name: "A", tintRaw: nil, iconName: nil)
        let groupB = HomeDestinationCatalog.GroupOption(id: UUID(), name: "B", tintRaw: nil, iconName: nil)
        let inGroupA = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: nil, path: "/repos/plume", workspaceKindRaw: "", createdAt: Date()
        )
        let inGroupB = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: nil, path: "/docs/notes", workspaceKindRaw: "", createdAt: Date()
        )
        let ungrouped = HomeComposerInputs.TaskInput(
            id: UUID(), groupID: nil, path: "/docs/notes", workspaceKindRaw: "", createdAt: Date()
        )
        var inputs: HomeComposerInputs {
            func moved(_ task: HomeComposerInputs.TaskInput, to group: UUID?) -> HomeComposerInputs.TaskInput {
                .init(
                    id: task.id, groupID: group, path: task.path,
                    workspaceKindRaw: task.workspaceKindRaw, createdAt: task.createdAt
                )
            }
            return HomeComposerInputs(
                groups: [groupA, groupB],
                tasks: [moved(inGroupA, to: groupA.id), moved(inGroupB, to: groupB.id), ungrouped]
            )
        }
    }

    private func fixture() -> Fixture {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/docs/notes"] = HomeProject(path: "/docs/notes", isRepository: false)
        return Fixture()
    }

    @Test func aDraftKeepsItsDestinationOnReentry() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        model.chooseGroup(f.groupB.id)
        model.chooseProject("/docs/notes")

        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true, keepsDraftDestination: true)
        #expect(model.destination.groupID == f.groupB.id)
        #expect(model.destination.projectPath == "/docs/notes")
    }

    @Test func noDraftTakesTheLastTasksDestinationOnReentry() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupB.id, picksDefaults: true)
        model.chooseGroup(f.groupA.id)
        model.chooseProject("/repos/plume")

        await model.refresh(f.inputs, recentTaskID: f.inGroupB.id, picksDefaults: true)
        #expect(model.destination.groupID == f.groupB.id)
        #expect(model.destination.projectPath == "/docs/notes")
    }

    @Test func aDraftWithNoDestinationYetStillTakesTheDefaults() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupB.id, picksDefaults: true, keepsDraftDestination: true)
        #expect(model.destination.groupID == f.groupB.id)
    }

    @Test func aDraftsDestinationStillDropsAFolderThatWasDeleted() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        model.chooseProject("/docs/notes")

        disk.projects["/docs/notes"] = nil
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true, keepsDraftDestination: true)
        #expect(model.destination.projectPath == "/repos/plume")
    }

    @Test func composingInAGroupSelectsItsPluralityProject() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        model.startInGroup(f.groupB.id)
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true, keepsDraftDestination: true)
        #expect(model.destination.groupID == f.groupB.id)
        #expect(model.destination.projectPath == "/docs/notes")
        #expect(model.destination.workspace == .projectFolder)
    }

    @Test func composingInAnEmptyGroupFallsBackToTheDefaultProject() async {
        let f = fixture()
        let empty = HomeDestinationCatalog.GroupOption(id: UUID(), name: "Empty", tintRaw: nil, iconName: nil)
        var inputs = f.inputs
        inputs.groups.append(empty)
        let model = model()
        await model.refresh(inputs, recentTaskID: f.inGroupB.id, picksDefaults: true)
        model.chooseProject("/repos/plume")
        model.startInGroup(empty.id)
        await model.refresh(inputs, recentTaskID: f.inGroupB.id, keepsDraftDestination: true)
        #expect(model.destination.groupID == empty.id)
        #expect(model.destination.projectPath == "/docs/notes")
    }

    @Test func composingInAGroupWhileHomeShowsAppliesOnTheNextRefresh() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        let before = model.groupRequests
        model.startInGroup(f.groupB.id)
        #expect(model.groupRequests == before + 1)
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id)
        #expect(model.destination.groupID == f.groupB.id)
        #expect(model.destination.projectPath == "/docs/notes")
    }

    @Test func composingInAGroupOfTheShownProjectKeepsTheWorktreeListing() async {
        let f = fixture()
        disk.worktrees = [GitWorktree(path: "/repos/plume", branch: "main", isMain: true)]
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        await model.loadWorktrees()
        #expect(model.workspaceBranch != nil)
        model.startInGroup(f.groupA.id)
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id)
        #expect(model.destination.projectPath == "/repos/plume")
        #expect(model.workspaceBranch != nil)
    }

    @Test func anAddedFolderIsChosenWhenAnUnrelatedRefreshRunsMeanwhile() async {
        let f = fixture()
        disk.projects["/docs/other"] = HomeProject(path: "/docs/other", isRepository: false)
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        async let added: Void = model.addFolder("/docs/other")
        async let other: Void = model.refresh(f.inputs, recentTaskID: f.inGroupA.id)
        _ = await (added, other)
        #expect(model.destination.projectPath == "/docs/other")
    }

    @Test func aGroupRequestBeatsAnAddedFolder() async {
        let f = fixture()
        disk.projects["/docs/other"] = HomeProject(path: "/docs/other", isRepository: false)
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        model.startInGroup(f.groupA.id)
        await model.addFolder("/docs/other")
        #expect(model.destination.groupID == f.groupA.id)
        #expect(model.destination.projectPath == "/repos/plume")
    }

    @Test func theEntryRevealsAfterItsWorktreeReload() async {
        let f = fixture()
        let model = model()
        model.beginEntry()
        model.startInGroup(f.groupA.id)
        await model.refresh(f.inputs, recentTaskID: nil, picksDefaults: true)
        #expect(!model.isDestinationResolved)
        await model.loadWorktrees()
        #expect(model.isDestinationResolved)
    }

    @Test func anEntryWithoutARequestRevealsAtOnce() async {
        let f = fixture()
        let model = model()
        model.beginEntry()
        await model.refresh(f.inputs, recentTaskID: nil, picksDefaults: true)
        #expect(model.isDestinationResolved)
    }

    @Test func composingInAGroupIsConsumedOnce() async {
        let f = fixture()
        let model = model()
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id, picksDefaults: true)
        model.startInGroup(f.groupB.id)
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id)
        model.chooseGroup(f.groupA.id)
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id)
        #expect(model.destination.groupID == f.groupA.id)
    }

    @Test func aPrefillFromAnUngroupedTaskIsUngrouped() async {
        let f = fixture()
        let model = model()
        model.prefill(fromTaskID: f.ungrouped.id, directory: nil)
        await model.refresh(f.inputs, recentTaskID: f.inGroupA.id)
        #expect(model.destination.groupID == nil)
        #expect(model.destination.projectPath == "/docs/notes")
    }

    // MARK: Restored destination

    private final class Saved {
        var destinations: [HomeDestination] = []
    }

    private func restoringModel(_ restored: HomeDestination?, saved: Saved = Saved()) -> HomeComposerModel {
        HomeComposerModel(
            resolve: { [disk] in disk.resolve($0) },
            configuredFolders: { [] },
            listWorktrees: { [disk] _ in (disk.worktrees, "main") },
            restore: { restored },
            saveDestination: { saved.destinations.append($0) }
        )
    }

    private struct TwoProjects {
        let group = HomeDestinationCatalog.GroupOption(id: UUID(), name: "Work", tintRaw: nil, iconName: nil)
        let recent = UUID()
        var inputs: HomeComposerInputs {
            HomeComposerInputs(groups: [group], tasks: [
                .init(id: recent, groupID: nil, path: "/repos/plume", workspaceKindRaw: "", createdAt: Date()),
                .init(id: UUID(), groupID: group.id, path: "/repos/notes", workspaceKindRaw: "", createdAt: Date()),
            ])
        }
    }

    private func twoProjects() -> TwoProjects {
        disk.projects["/repos/plume"] = HomeProject(path: "/repos/plume", isRepository: true)
        disk.projects["/repos/notes"] = HomeProject(path: "/repos/notes", isRepository: true)
        return TwoProjects()
    }

    @Test func aRestoredDestinationWinsOverTheLastOpenTask() async {
        let f = twoProjects()
        let restored = HomeDestination(
            groupID: f.group.id, projectPath: "/repos/notes", workspace: .newWorktree, subfolder: "docs"
        )
        let model = restoringModel(restored)

        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)

        #expect(model.destination == restored)
    }

    @Test func aRestoredProjectThatIsGoneFallsBack() async {
        let f = twoProjects()
        let model = restoringModel(HomeDestination(
            groupID: f.group.id, projectPath: "/repos/gone", workspace: .newWorktree, subfolder: "docs"
        ))

        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)

        #expect(model.destination.groupID == f.group.id)
        #expect(model.destination.projectPath == "/repos/notes")
        #expect(model.destination.subfolder == nil)
    }

    @Test func aRestoredGroupThatIsGoneFallsBack() async {
        let f = twoProjects()
        let model = restoringModel(HomeDestination(groupID: UUID(), projectPath: "/repos/plume", workspace: .projectFolder))

        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)

        #expect(model.destination.groupID == f.group.id)
        #expect(model.destination.projectPath == "/repos/plume")
    }

    @Test func aRestoredFolderNoTaskUsesIsListed() async {
        let f = twoProjects()
        disk.projects["/docs/added"] = HomeProject(path: "/docs/added", isRepository: false)
        let model = restoringModel(HomeDestination(groupID: nil, projectPath: "/docs/added", workspace: .projectFolder))

        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)

        #expect(model.destination.projectPath == "/docs/added")
    }

    @Test func aPrefillWinsOverTheRestoredDestination() async {
        let f = twoProjects()
        let model = restoringModel(HomeDestination(groupID: f.group.id, projectPath: "/repos/notes", workspace: .projectFolder))
        model.prefill(fromTaskID: f.recent, directory: nil)

        await model.refresh(f.inputs, recentTaskID: nil, picksDefaults: true)

        #expect(model.destination.projectPath == "/repos/plume")
    }

    @Test func theRestoredDestinationAppliesOnlyOnce() async {
        let f = twoProjects()
        let model = restoringModel(HomeDestination(groupID: f.group.id, projectPath: "/repos/notes", workspace: .projectFolder))
        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)

        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)

        #expect(model.destination.projectPath == "/repos/plume")
    }

    @Test func everyDestinationFromTheFirstPickIsSaved() async {
        let f = twoProjects()
        let saved = Saved()
        let model = restoringModel(nil, saved: saved)
        model.chooseProject("/repos/notes")
        #expect(saved.destinations.isEmpty)

        await model.refresh(f.inputs, recentTaskID: f.recent, picksDefaults: true)
        #expect(saved.destinations.last?.projectPath == "/repos/plume")

        model.chooseProject("/repos/notes")
        model.chooseSubfolder("docs")
        #expect(saved.destinations.last == model.destination)
        #expect(saved.destinations.last?.subfolder == "docs")
    }
}
