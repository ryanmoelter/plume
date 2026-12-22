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

    @Test func aChildsHiddenNoteTakesTheHeldOnesWithItToo() {
        let report = Note(childID: UUID(), text: "report")
        let childsMessage = Note(childID: UUID(), text: "message", kind: .message)
        #expect(policy(held: [message("h")], waking: [report]).waitingMessages.map(\.timing) == [.withNextTurn])
        #expect(policy(held: [message("h")], waking: [report, childsMessage]).waitingMessages.map(\.timing)
            == [.whenAgentIsFree])
        #expect(policy(held: [message("h"), report]).waitingMessages.map(\.timing) == [.withNextMessage])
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

    @Test func aPlansAnswerCarriesEveryMessage() {
        for message in policy(held: [message("h")], waking: [message("w")]).waitingMessages {
            #expect(message.timing(awaitingPlanAnswer: true) == .withPlanAnswer)
            #expect(message.timing(awaitingPlanAnswer: false) == .whenAgentIsFree)
        }
    }

    @Test func eachTimingHasItsCaption() {
        let captions: [(Timing, String)] = [
            (.whenAgentIsFree, "Sent when the agent is free"),
            (.withNextTurn, "Sent with the agent's next turn"),
            (.withNextMessage, "Sent with your next message"),
            (.withPlanAnswer, "Sent with your answer to the plan")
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
        #expect(chip.state.caption == "Sent with your next message")
    }

    @MainActor
    @Test func aChipShowsWhatSendsIt() throws {
        #expect(try chip(message("h")).symbol == "envelope")
        #expect(try chip(message("h")).control.value == "held")
        #expect(try chip(message("h"), awaitingPlanAnswer: true).control.value == "held for plan")
        #expect(try chip(message("h"), awaitingPlanAnswer: true).state.caption == "Sent with your answer to the plan")
        let waiting = try #require(policy(waking: [message("w")]).waitingMessages.first)
        let chip = QueuedMessageItem(waiting, awaitingPlanAnswer: false) {}
        #expect(chip.symbol == "clock")
        #expect(chip.control.value == "queued")
    }

    @MainActor
    @Test func theStackLeavesRoomForTheChat() {
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 0) == nil)
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 1000) == 400)
        #expect(QueuedMessageStack.maxHeight(inChatOfHeight: 100) == 80)
    }
}
