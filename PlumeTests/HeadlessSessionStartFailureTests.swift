import Foundation
import Testing
@testable import Plume

/// `startFailure` is what the chat shows in place of a conversation that
/// never began, so it has to stay silent for a session that is merely idle or
/// was stopped on purpose.
@MainActor
struct HeadlessSessionStartFailureTests {
    private func makeSession() -> HeadlessSession {
        HeadlessSession(tabID: UUID(), taskID: UUID())
    }

    @Test func aSessionThatNeverRanReportsNothing() {
        #expect(makeSession().startFailure == nil)
    }

    /// `stop()` exits without an error, so a session the user closed must not
    /// read as a failed start.
    @Test func aStoppedSessionReportsNothing() {
        let session = makeSession()
        session.stop()

        #expect(session.hasExited)
        #expect(session.startFailure == nil)
    }

    @Test func aFailedPreflightReportsItsReason() throws {
        let session = makeSession()
        session.failToLaunch(reason: "claude: command not found")

        let failure = try #require(session.startFailure)
        #expect(failure.remedy == .installCLI)
        #expect(failure.detail == "claude: command not found")
    }

    @Test func aMissingTranscriptIsReportedBeforeTheProcessExits() throws {
        let session = makeSession()
        let line = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: 1111"]}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))

        #expect(!session.hasExited)
        #expect(session.startFailure == .missingChat)
    }

    /// A launch that asked to fork records a session id the CLI never wrote,
    /// so the retry the generic classification offers would resume a
    /// conversation that does not exist. Every failure of a fork has to reach
    /// `.redoInstead` instead, whatever the stderr line says.
    @Test func aForkThatDiesIsNeverOfferedARetry() throws {
        let session = makeSession()
        session.start(
            workingDirectory: nil,
            permissionMode: nil,
            resumeSessionID: "session-1",
            settingsPath: nil,
            fork: HeadlessCommand.Fork(newSessionID: "session-2", cutAfterMessageUUID: "cut"),
            spawn: { _, _, _, _ in }
        )
        session.failToLaunch(reason: "something the classifier has never seen")

        let failure = try #require(session.startFailure)
        #expect(failure.remedy == .redoInstead)
    }
}
