import Foundation

@MainActor
extension WorkTask {
    /// One entry per distinct directory the task's agent tabs are open in.
    var agentDirectories: [String] {
        TaskRowDetails.distinctDirectories(
            agentTabDirectories: agentTabDirectories(of: orderedLiveTabs),
            fallbackDirectory: storedTabDirectory
        )
    }

    /// The folder of each agent tab among `tabs`, in order, by
    /// `TaskRowDetails.agentTabDirectories`.
    func agentTabDirectories(of tabs: [TaskTab]) -> [String?] {
        let agentTabs = tabs.filter { $0.kind == .agent }
        return TaskRowDetails.agentTabDirectories(
            agentTabs.map { TabDirectoryStore.shared.directory(for: $0) },
            savedAgentDirectory: agentTabs.lazy.compactMap(\.workingDirectoryPath).first { !$0.isEmpty },
            taskDirectory: storedTabDirectory
        )
    }

    /// The first folder any tab saved, for a task whose agent tabs have none.
    var storedTabDirectory: String? {
        orderedLiveTabs.lazy.compactMap(\.workingDirectoryPath).first { !$0.isEmpty }
    }

    func displayedBranch(in directory: String) -> String? {
        GitState.displayedBranch(
            state: GitStateStore.shared.state(for: directory),
            storedBranchName: storedBranchName(in: directory)
        )
    }

    /// The first branch saved on a tab in `directory`.
    func storedBranchName(in directory: String) -> String? {
        orderedLiveTabs.lazy
            .filter { TabDirectoryStore.shared.directory(for: $0) == directory }
            .compactMap(\.branchName)
            .first
    }

    /// The branches whose names can carry the tab's working Linear issue:
    /// what its directory has checked out, plus the branch it was made on.
    func linearBranches(of tab: TaskTab) -> [String] {
        var branches: [String] = []
        if let directory = agentTabDirectories(of: [tab]).first ?? nil, let branch = displayedBranch(in: directory) {
            branches.append(branch)
        }
        if let branch = tab.branchName, !branches.contains(branch) { branches.append(branch) }
        return branches
    }

    /// The branches of a task with no agent tab: what each directory has
    /// checked out, plus the branch each live tab was made on.
    var legacyLinearBranches: [String] {
        var branches = agentDirectories.compactMap(displayedBranch(in:))
        for branch in orderedLiveTabs.compactMap(\.branchName) where !branches.contains(branch) {
            branches.append(branch)
        }
        return branches
    }
}
