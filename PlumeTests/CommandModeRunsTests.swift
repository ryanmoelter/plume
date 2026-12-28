import Foundation
import Testing
@testable import Plume

@MainActor
struct CommandModeRunsTests {
    @Test func discardingQueuedOutputRemovesItsImagesAndLeavesOtherMessages() async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        let session = CodexSession(tabID: tabID, taskID: UUID())
        session.submit(text: "Keep this")
        let runID: UUID = await withCheckedContinuation { continuation in
            runs.start("printf hello", in: nil, tabID: tabID) { id, result in
                session.submit(blocks: [.text(result.transcriptText), .image(ChatImage(mediaType: "image/png", base64: "pixel"))])
                continuation.resume(returning: id)
            }
        }
        #expect(session.queuedMessages.count == 2)
        runs.cancel(runID, tabID: tabID, session: session)
        #expect(session.queuedMessages.map(\.plainText) == ["Keep this"])
        #expect(runs.runs(forTab: tabID).isEmpty)
    }

    @Test func aFinishedRunWaitsToBeRetired() async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        let result = await withCheckedContinuation { continuation in
            runs.start("echo hi", in: nil, tabID: tabID) { continuation.resume(returning: $1) }
            #expect(runs.runs(forTab: tabID).map(\.command) == ["echo hi"])
        }
        #expect(result.stdout == "hi")

        // The chip stays up until its output is actually on the wire: the
        // text it carries is tagged markup, not the command the user ran.
        let run = try #require(runs.runs(forTab: tabID).first)
        #expect(run.isQueued)
        #expect(runs.queuedText(forTab: tabID) == [result.transcriptText])

        runs.finish(run.id, tabID: tabID)
        #expect(runs.runs(forTab: tabID).isEmpty)
        #expect(runs.queuedText(forTab: tabID).isEmpty)
    }

    /// The composer retires a run from inside `onFinish`, so the id it gets
    /// there has to be the listed run's — finishing with any other id leaves
    /// the chip up for good.
    @Test func onFinishNamesTheRunItIsFor() async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        let (finishedID, returnedID) = await withCheckedContinuation { continuation in
            var returned: UUID?
            returned = runs.start("echo hi", in: nil, tabID: tabID) { runID, _ in
                continuation.resume(returning: (runID, returned))
            }
        }
        #expect(finishedID == returnedID)
        #expect(runs.runs(forTab: tabID).map(\.id) == [finishedID])

        runs.finish(finishedID, tabID: tabID)
        #expect(runs.runs(forTab: tabID).isEmpty)
    }

    @Test(.hangGuard) func aCancelledRunSendsNothing() async throws {
        try await expectCancellation(byForgettingTheTab: false)
    }

    @Test(.hangGuard) func forgettingATabCancelsItsRuns() async throws {
        try await expectCancellation(byForgettingTheTab: true)
    }

    private func expectCancellation(byForgettingTheTab: Bool) async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        var delivered = false
        let runID = runs.start("echo $$; exec sleep 600", in: nil, tabID: tabID) { _, _ in delivered = true }
        await waitForObservedCondition { Int32(runs.runs(forTab: tabID).first?.latestOutput ?? "") != nil }
        let pid = try #require(Int32(runs.runs(forTab: tabID).first?.latestOutput ?? ""))

        if byForgettingTheTab { runs.forget(tabID: tabID) } else { runs.cancel(runID, tabID: tabID) }
        #expect(runs.runs(forTab: tabID).isEmpty)
        #expect(await isGone(pid))
        // A run started after the command ended reports after it would have.
        await withCheckedContinuation { continuation in
            runs.start("true", in: nil, tabID: UUID()) { _, _ in continuation.resume() }
        }
        #expect(!delivered)
    }
}

/// A command's output is queued like any other turn, but its own chip already
/// tells that story — so the queued list hides it. The list's visibility has
/// to follow the filtered result, not the raw queue.
@MainActor
struct QueuedProseTests {
    private let command = "<bash-input>ls</bash-input>\n<bash-stdout>foo</bash-stdout><bash-stderr></bash-stderr>"

    @Test func aCommandsOutputIsLeftToItsChip() {
        let prose = ChatTabView.prose(
            in: [[.text(command)]],
            spokenFor: [command]
        )
        #expect(prose.isEmpty)
    }

    @Test func aTypedMessageStillShows() {
        let prose = ChatTabView.prose(
            in: [[.text("hello")]],
            spokenFor: [command]
        )
        #expect(prose.map(\.element.plainText) == ["hello"])
    }

    /// The offset indexes the real queue, since removing a row calls through
    /// to `removeQueuedMessage(at:)` — a filtered index would drop the wrong
    /// message.
    @Test func offsetsIndexTheUnfilteredQueue() {
        let prose = ChatTabView.prose(
            in: [[.text(command)], [.text("hello")]],
            spokenFor: [command]
        )
        #expect(prose.map(\.offset) == [1])
    }
}

/// Retiring the last run empties the chip list, so whatever observes the
/// queue has to outlive that list — otherwise the run stays queued, its text
/// stays "spoken for", and the message it stood in for is hidden forever.
@MainActor
struct RunRetirementTests {
    @Test func retiringTheLastRunClearsWhatItSpokeFor() async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        let result = await withCheckedContinuation { continuation in
            runs.start("echo hi", in: nil, tabID: tabID) { continuation.resume(returning: $1) }
        }
        let run = try #require(runs.runs(forTab: tabID).first)
        #expect(runs.queuedText(forTab: tabID) == [result.transcriptText])

        runs.finish(run.id, tabID: tabID)

        // Nothing is spoken for any more, so a queued message with this text
        // would show rather than stay hidden behind a chip that is gone.
        #expect(runs.queuedText(forTab: tabID).isEmpty)
        #expect(ChatTabView.prose(
            in: [[.text(result.transcriptText)]],
            spokenFor: runs.queuedText(forTab: tabID)
        ).count == 1)
    }

    /// So `! plume notify` and `! plume tab new` reach this app and this tab.
    @Test func aCommandRunsWithItsTabsPlumeEnvironment() async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        let taskID = UUID()
        let result = await withCheckedContinuation { continuation in
            runs.start(
                #"printf '%s|%s|%s|%s' "$PLUME" "$PLUME_TAB_ID" "$PLUME_TASK_ID" "$PLUME_SOCKET""#,
                in: nil,
                tabID: tabID,
                taskID: taskID
            ) { continuation.resume(returning: $1) }
        }
        let socket = CLIServer.shared.socketPath ?? ""
        #expect(result.stdout == "1|\(tabID.uuidString)|\(taskID.uuidString)|\(socket)")
    }

    @Test func aCommandWithNoTaskStillNamesItsTab() async throws {
        let runs = CommandModeRuns()
        let tabID = UUID()
        let result = await withCheckedContinuation { continuation in
            runs.start(#"printf '%s|%s' "$PLUME_TAB_ID" "$PLUME_TASK_ID""#, in: nil, tabID: tabID) {
                continuation.resume(returning: $1)
            }
        }
        #expect(result.stdout == "\(tabID.uuidString)|")
    }
}
