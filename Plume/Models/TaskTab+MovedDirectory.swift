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

    /// The checkout a tab moving from `previous` to `path` ends up in, or nil
    /// when it stays in the same checkout and `repoPath` already names its
    /// repository. A move within one checkout keeps the stored branch, which
    /// may name a worktree Plume made for the tab.
    nonisolated static func checkoutAfterMove(from previous: String?, to path: String, repoPath: String?) async -> MovedCheckout? {
        let destination = await GitService.shared.checkoutFacts(containing: path)
        let origin: CheckoutFacts? = if let previous { await GitService.shared.checkoutFacts(containing: previous) } else { nil }
        if isSameFolder(destination?.checkoutRoot, origin?.checkoutRoot),
           isSameFolder(destination?.repositoryDirectory, repoPath) {
            return nil
        }
        guard let destination else { return MovedCheckout(repoPath: nil, branchName: nil) }
        let branch = await GitService.shared.currentBranch(in: path)
        return MovedCheckout(repoPath: destination.repositoryDirectory, branchName: branch == "HEAD" ? nil : branch)
    }

    func adopt(_ checkout: MovedCheckout) {
        workspaceKind = .directory
        repoPath = checkout.repoPath
        branchName = checkout.branchName
    }

    nonisolated private static func isSameFolder(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == b }
        return URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }
}

/// The repository and branch a tab takes on moving into another checkout;
/// both nil outside git.
nonisolated struct MovedCheckout: Equatable, Sendable {
    let repoPath: String?
    let branchName: String?
}
