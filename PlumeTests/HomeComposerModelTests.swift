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

    @Test func aPrefillBeforeTheListingLoadsSelectsTheWorktreeOnce() async {
        let (model, inputs, taskID) = prefilledModel()
        model.prefill(fromTaskID: taskID, directory: Self.fixDirectory)
        await model.refresh(inputs, recentTaskID: nil)
        await model.loadWorktrees()
        #expect(model.destination.workspace == Self.fix)

        model.chooseWorkspace(.newWorktree)
        await model.loadWorktrees()
        #expect(model.destination.workspace == .newWorktree)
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
        #expect(model.destination.workspace != Self.fix)
    }

    @Test func requestingFocusCountsUp() {
        let model = model()
        model.requestFocus()
        model.requestFocus()
        #expect(model.focusRequests == 2)
    }
}
