import Foundation

/// What decides where `claude` launches for a tab, read from the tab up front
/// so the transcript can be searched off the main actor.
nonisolated struct ClaudeLaunchFolder: Sendable {
    let current: String?
    let resumeSessionID: String?
    let moved: String?
    let recordedTranscript: String?

    @MainActor
    init(tab: TaskTab, resumeSessionID: String?) {
        current = TabDirectoryStore.shared.directory(for: tab)
        self.resumeSessionID = resumeSessionID
        moved = resumeSessionID.flatMap(tab.movedDirectory(forSession:))
        recordedTranscript = tab.sessionJSONLPath
    }

    /// A resume runs from where the session was launched, not from where the
    /// tab is now. The CLI moves a session back into a worktree it entered with
    /// `EnterWorktree` itself, and refuses to resume from inside that worktree
    /// when git can't confirm it is one. A session `/cd` moved is the exception: a
    /// resume doesn't restore that move, so it runs from the folder moved to,
    /// unless that folder is inside such a worktree.
    ///
    /// The CLI finds a session by id from any folder, so a deleted launch
    /// folder falls back to the tab's own, even inside such a worktree. With
    /// neither left, this returns the missing launch folder, for the caller to
    /// name.
    ///
    /// Reads the whole transcript.
    func resolve() -> String? {
        guard let resumeSessionID, !resumeSessionID.isEmpty else { return current }
        let recorded = recordedTranscript.flatMap { SessionJSONLReader.hasContent(atPath: $0) ? $0 : nil }
        let transcript = recorded ?? SessionJSONLReader.locateTranscript(sessionID: resumeSessionID)
        if let moved, !SessionJSONLReader.isInsideActiveWorktree(moved, transcriptPath: transcript) {
            return moved
        }
        let launched = transcript.flatMap(SessionJSONLReader.launchDirectory(atPath:))
        return TabDirectoryStore.existingFolder(launched)
            ?? TabDirectoryStore.existingFolder(current)
            ?? launched ?? current
    }
}
