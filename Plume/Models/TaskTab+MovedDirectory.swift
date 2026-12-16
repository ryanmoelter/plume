import Foundation

extension TaskTab {
    /// Where `/cd` moved `sessionID`, while that folder still exists.
    func movedDirectory(forSession sessionID: String) -> String? {
        guard !sessionID.isEmpty, movedDirectorySessionID == sessionID, let path = movedDirectoryPath else { return nil }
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
    }

    /// Lets a tab resuming `sessionID` from `parent` start where `/cd` moved it.
    func inheritMove(from parent: TaskTab, sessionID: String) {
        guard let moved = parent.movedDirectory(forSession: sessionID) else { return }
        recordMove(to: moved, sessionID: sessionID)
    }
}
