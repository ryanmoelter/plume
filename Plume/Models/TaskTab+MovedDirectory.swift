import Foundation
import SwiftData

extension TaskTab {
    /// Where `/cd` moved `sessionID`, while that folder still exists.
    func movedDirectory(forSession sessionID: String) -> String? {
        guard !sessionID.isEmpty,
              movedDirectorySessionID == sessionID || movedDirectoryForkedFromSessionID == sessionID,
              let path = movedDirectoryPath else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        return path
    }

    /// A move before the session has an id needs no record: the transcript's
    /// first `cwd` is already the folder moved to.
    func recordMove(to path: String, sessionID: String?) {
        guard let sessionID, !sessionID.isEmpty else { return }
        movedDirectoryPath = path
        movedDirectorySessionID = sessionID
        movedDirectoryForkedFromSessionID = nil
    }

    /// Lets a fork that resumes `parentSessionID` as `forkSessionID` start where
    /// `/cd` moved the parent, on its first launch and on every later one.
    func inheritMove(from parent: TaskTab, parentSessionID: String, forkSessionID: String) {
        guard let moved = parent.movedDirectory(forSession: parentSessionID) else { return }
        recordMove(to: moved, sessionID: forkSessionID)
        movedDirectoryForkedFromSessionID = parentSessionID
    }

    /// Takes the tab's workspace into the repository `path` is in, when that
    /// is another repository. A move within one repository keeps the stored
    /// branch, which may still name a worktree Plume made for the tab.
    func followRepository(containing path: String) async {
        let repository = await GitService.shared.checkoutFacts(containing: path)?.repositoryDirectory
        guard !Self.isSameFolder(repository, repoPath) else { return }
        let branch = repository == nil ? nil : await GitService.shared.currentBranch(in: path)
        guard !isDeleted else { return }
        workspaceKind = .directory
        repoPath = repository
        branchName = branch == "HEAD" ? nil : branch
        try? modelContext?.save()
    }

    private static func isSameFolder(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == b }
        return URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }
}
