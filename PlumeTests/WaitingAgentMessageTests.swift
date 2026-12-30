import Foundation
import Testing
@testable import Plume

/// The chat lists waiting messages in the order one turn delivers them, and
/// each says what sends it. A message that would wake the agent takes the
/// held ones with it, so then none of them waits for the user.
struct WaitingAgentMessageTests {
    private typealias Note = ChildSessionWakePolicy.Note
    private typealias Timing = WaitingAgentMessage.Timing

    private let working = ChildSessionWakePolicy.Activity(parentIsWorking: true)

    private func message(_ text: String) -> Note {
        .init(childID: UUID(), text: text, kind: .fromOutside, waitingID: UUID())
    }

    private func policy(held: [Note] = [], waking: [Note] = []) -> ChildSessionWakePolicy {
        var policy = ChildSessionWakePolicy()
        for note in waking { _ = policy.noteArrived(note, wakes: true, working) }
        for note in held { _ = policy.noteArrived(note, wakes: false, working) }
        return policy
    }

    @Test func heldMessagesComeFirstAsTheyAreDelivered() {
        var policy = policy(held: [message("h1"), message("h2")], waking: [message("w1"), message("w2")])
        let shown = policy.waitingMessages.map(\.text)
        #expect(shown == ["h1", "h2", "w1", "w2"])
        #expect(policy.parentTurnFinished(interrupted: false, .init())?.map(\.text) == shown)
    }

    @Test func aHeldMessageAloneWaitsForTheUser() {
        #expect(policy(held: [message("h")]).waitingMessages.map(\.timing) == [.withNextMessage])
    }

    @Test func aWakingMessageTakesTheHeldOnesWithIt() {
        #expect(policy(waking: [message("w")]).waitingMessages.map(\.timing) == [.whenAgentIsFree])
        #expect(policy(held: [message("h")], waking: [message("w")]).waitingMessages.map(\.timing)
            == [.whenAgentIsFree, .whenAgentIsFree])
    }

    @Test func aMessageThatNeedsTheUserWaitsForThemWhateverElseWaits() {
        var needsUser = message("n")
        needsUser.needsUser = true
        #expect(policy(held: [needsUser], waking: [message("w")]).waitingMessages.map(\.timing)
            == [.withNextMessage, .whenAgentIsFree])
    }

    /// A report waits for the other children, and a child's message doesn't.
    @Test func aChildsReportWaitsLongerThanItsMessage() {
        let report = Note(childID: UUID(), text: "report", waitingID: UUID())
        let childsMessage = Note(childID: UUID(), text: "message", kind: .message, waitingID: UUID())
        #expect(policy(held: [message("h")], waking: [report]).waitingMessages.map(\.timing)
            == [.whenChildSessionsAreFree, .whenChildSessionsAreFree])
        #expect(policy(waking: [report, childsMessage]).waitingMessages.map(\.timing) == [.whenAgentIsFree, .whenAgentIsFree])
        #expect(policy(held: [report]).waitingMessages.map(\.timing) == [.withNextMessage])
    }

    @Test func afterAnInterruptEverythingWaitsForTheUser() {
        var policy = policy(held: [message("h")], waking: [message("w")])
        _ = policy.parentTurnFinished(interrupted: true, .init())
        #expect(policy.waitingMessages.map(\.timing) == [.withNextMessage, .withNextMessage])
    }

    @Test func removingTheWakingMessageLeavesTheHeldOneToTheUser() throws {
        let waking = message("w")
        var policy = policy(held: [message("h")], waking: [waking])
        policy.removeWaiting([try #require(waking.waitingID)])
        #expect(policy.waitingMessages.map(\.text) == ["h"])
        #expect(policy.waitingMessages.map(\.timing) == [.withNextMessage])
        #expect(policy.userWillSend().all.map(\.text) == ["h"])
    }

    @Test func aWaitingPlanHoldsEveryMessage() {
        for message in policy(held: [message("h")], waking: [message("w")]).waitingMessages {
            #expect(message.timing(awaitingPlanAnswer: true) == .withPlanFeedback)
            #expect(message.timing(awaitingPlanAnswer: false) == .whenAgentIsFree)
        }
    }

    @Test func eachTimingHasItsCaption() {
        let captions: [(Timing, String)] = [
            (.whenAgentIsFree, "Sends when the agent is free"),
            (.whenChildSessionsAreFree, "Sends when the agent and its child sessions are free"),
            (.withNextMessage, "Sends with your next message"),
            (.withPlanFeedback, "Sends with your next message or plan feedback")
        ]
        for (timing, caption) in captions { #expect(timing.caption == caption) }
    }

    // MARK: - The chip

    @MainActor
    private func chip(_ note: Note, awaitingPlanAnswer: Bool = false) throws -> QueuedMessageItem {
        let message = try #require(policy(held: [note]).waitingMessages.first)
        return QueuedMessageItem(message, awaitingPlanAnswer: awaitingPlanAnswer) {}
    }

    @MainActor
    @Test func aQuotaAlertKeepsItsKindAndIcon() throws {
        let text = ChildSessionFormats.quotaAlertNote(
            [.init(windowID: "5h", label: "5h", percent: 90, resetsAt: nil, threshold: 90)],
            provider: "Claude", now: Date(timeIntervalSince1970: 0)
        )
        let note = Note(childID: nil, text: text, kind: .fromOutside, quotaWindows: ["5h"], waitingID: UUID())
        #expect(policy(held: [note]).waitingMessages.first?.kind == .quotaAlert)

        let chip = try chip(note)
        #expect(chip.text == "5h quota at 90%")
        #expect(chip.sender == nil)
        #expect(chip.symbol == "chart.pie")
        #expect(chip.symbolLabel == "Quota alert")
        #expect(chip.state.caption == "Sends with your next message")
    }

    private let child = ChildSessionFormats.Participant(sessionID: "6F1C", title: "Fix login", name: nil)

    @MainActor
    @Test(arguments: [true, false])
    func aSessionStartingShowsAsAnEventTheAgentKeeps(fromProposal: Bool) throws {
        let text = fromProposal
            ? ChildSessionFormats.proposalStartedNote(taskID: "t1", title: "Fix login", child: child)
            : ChildSessionFormats.offerStartedNote(title: "Fix login", child: child)
        let note = Note(childID: UUID(), text: text, kind: .message, waitingID: UUID(), isRemovable: false)
        let chip = try chip(note)
        #expect(chip.text == (fromProposal ? "Started from its proposal" : "Started from its offer"))
        #expect(chip.sender == .init(name: "Fix login", relation: .childSession))
        #expect(chip.voice == .plume)
        #expect(chip.onRemove == nil)

        var policy = policy(held: [note])
        #expect(policy.removeWaiting([try #require(note.waitingID)]).isEmpty)
        #expect(policy.waitingMessages.count == 1)
    }

    @MainActor
    @Test func aClosedChildsNoteShowsItsChatLine() throws {
        let text = ChildSessionFormats.messageRemovedNote(recipient: child, text: "Run the tests", .closed)
        let chip = try chip(.init(childID: UUID(), text: text, kind: .message, waitingID: UUID()))
        #expect(chip.text == "Fix login was closed before it read your message: Run the tests")
        #expect(chip.symbol == "arrow.turn.down.right")
        #expect(chip.sender == nil)
        #expect(chip.voice == .plume)
        #expect(chip.onRemove != nil)
    }

    @MainActor
    @Test func aRemovalNoticeShowsItsChatLineWithTheMessageIcon() throws {
        let text = ChildSessionFormats.messageRemovedNote(recipient: child, text: "Run the tests")
        let chip = try chip(.init(childID: nil, text: text, kind: .fromOutside, waitingID: UUID()))
        #expect(chip.text == "You removed this agent's message to Fix login before it was read: Run the tests")
        #expect(chip.symbol == "bubble.left.and.bubble.right")
        #expect(chip.sender == nil)
        #expect(chip.voice == .plume)
    }

    @MainActor
    @Test func theRemoveButtonSaysWhenTheSenderIsTold() throws {
        let waiting = try #require(policy(held: [message("h")]).waitingMessages.first)
        func help(tellsSender: Bool) -> String {
            QueuedMessageItem(waiting, awaitingPlanAnswer: false, removalTellsSender: tellsSender) {}.removeHelp
        }
        #expect(help(tellsSender: true) == "Remove message and tell the sender")
        #expect(help(tellsSender: false) == "Remove message")
    }

    @MainActor
    @Test func aChipShowsWhatSendsIt() throws {
        #expect(try chip(message("h")).symbol == "envelope")
        #expect(try chip(message("h")).control.value == "held")
        #expect(try chip(message("h"), awaitingPlanAnswer: true).control.value == "held for plan")
        #expect(try chip(message("h"), awaitingPlanAnswer: true).state.caption == "Sends with your next message or plan feedback")
        let waiting = try #require(policy(waking: [message("w")]).waitingMessages.first)
        let chip = QueuedMessageItem(waiting, awaitingPlanAnswer: false) {}
        #expect(chip.symbol == "clock")
        #expect(chip.control.value == "queued")
    }

    @MainActor
    @Test func theStackLeavesRoomForTheChat() {
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 0, composerHeight: 0) == nil)
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 1000, composerHeight: 200) == 400)
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 1000, composerHeight: 300) == 350)
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 811, composerHeight: 100) == 355)
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 200, composerHeight: 100) == 80)
    }
}
