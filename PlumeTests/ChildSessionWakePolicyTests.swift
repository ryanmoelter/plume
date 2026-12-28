import Foundation
import Testing
@testable import Plume

/// Notes that wake reach the parent once it is idle and none of its children
/// is working, and batch until then. A child's message doesn't wait for
/// working children: it wakes an idle parent 2 s after it arrived, with every
/// note waiting then. Reports that don't wake are held, the
/// latest per child, until the parent's next turn; a message is never dropped
/// or replaced. After the user interrupts the parent, everything waits for
/// the user's next message.
struct ChildSessionWakePolicyTests {
    private let childA = UUID()
    private let childB = UUID()
    private let idle = ChildSessionWakePolicy.Activity()
    private let parentWorking = ChildSessionWakePolicy.Activity(parentIsWorking: true)
    private let childWorking = ChildSessionWakePolicy.Activity(childIsWorking: true)

    private func note(_ child: UUID, _ text: String) -> ChildSessionWakePolicy.Note {
        .init(childID: child, text: text)
    }

    private func message(_ child: UUID, _ text: String) -> ChildSessionWakePolicy.Note {
        .init(childID: child, text: text, kind: .message)
    }

    @Test func aWakingNoteReachesAnIdleParentAtOnce() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "a"), wakes: true, idle) == [note(childA, "a")])
        #expect(policy.isEmpty)
    }

    @Test func nothingWakesAParentWhosePlanWaitsForAnAnswer() {
        var policy = ChildSessionWakePolicy()
        let planWaits = ChildSessionWakePolicy.Activity(parentAwaitsPlanAnswer: true)
        #expect(policy.noteArrived(note(childA, "a"), wakes: true, planWaits) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, planWaits) == nil)
        #expect(policy.userWillSend().all == [note(childA, "a")])
    }

    @Test func onlyTheUsersMessageCarriesANoteThatNeedsTheUser() {
        var policy = ChildSessionWakePolicy()
        var held = message(childA, "held")
        held.needsUser = true
        var outside = ChildSessionWakePolicy.Note(childID: childA, text: "outside", kind: .fromOutside)
        outside.needsUser = true
        for note in [held, outside] { #expect(policy.noteArrived(note, wakes: false, idle) == nil) }

        #expect(policy.noteArrived(note(childB, "b"), wakes: true, idle) == [note(childB, "b")])
        #expect(policy.takeHeldFromOutside(parentIsLimited: true).isEmpty)
        #expect(policy.plumeWillSend(parentIsLimited: true).all.isEmpty)
        #expect(policy.userWillSend().all == [held, outside])
        #expect(policy.isEmpty)
    }

    @Test func aLimitedSendersNoteComesToNeedTheUserWithItsReadersAccess() {
        var limited = ChildSessionWakePolicy.Note(childID: childA, text: "limited", kind: .fromOutside)
        limited.isFromLimitedSender = true
        let other = ChildSessionWakePolicy.Note(childID: childB, text: "other", kind: .fromOutside)
        var needsUser = limited
        needsUser.needsUser = true
        func waiting() -> ChildSessionWakePolicy {
            var policy = ChildSessionWakePolicy()
            for note in [limited, other] { _ = policy.noteArrived(note, wakes: true, .init(parentIsWorking: true)) }
            return policy
        }

        var policy = waiting()
        #expect(policy.parentTurnFinished(interrupted: false, .init()) == [limited, other])

        policy = waiting()
        #expect(policy.parentTurnFinished(interrupted: false, .init(parentIsLimited: false)) == [other])
        #expect(policy.messageWakeDeadline == nil)
        // It stays with the user when its reader is limited again.
        #expect(policy.childrenChanged(.init()) == nil)
        #expect(policy.userWillSend().all == [needsUser])

        // Its access is read once a turn of its could go.
        policy = waiting()
        #expect(policy.parentTurnFinished(interrupted: false, .init(parentIsWorking: true, parentIsLimited: false)) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, .init()) == [limited, other])

        policy = ChildSessionWakePolicy()
        #expect(policy.notesPutBack(.init(waking: [limited]), .init(parentIsLimited: false)) == nil)
        #expect(policy.plumeWillSend(parentIsLimited: false).all.isEmpty)
        #expect(policy.held == [needsUser])
    }

    @Test func notesAFailedWakeCouldNotDeliverWaitForTheUser() {
        var policy = ChildSessionWakePolicy()
        let due = policy.noteArrived(note(childA, "a"), wakes: true, idle) ?? []
        _ = policy.noteArrived(note(childB, "b2"), wakes: false, idle)

        policy.deliveryFailed(due + [note(childB, "b1")])

        #expect(policy.parentTurnFinished(interrupted: false, idle) == nil)
        #expect(policy.userWillSend().all == [note(childA, "a"), note(childB, "b2")])
    }

    @Test func wakingNotesBatchWhileTheParentWorks() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "a"), wakes: true, parentWorking) == nil)
        #expect(policy.noteArrived(note(childB, "b"), wakes: true, parentWorking) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, parentWorking) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == [note(childA, "a"), note(childB, "b")])
    }

    @Test func wakingNotesBatchWhileAnotherChildWorks() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "a"), wakes: true, childWorking) == nil)
        #expect(policy.noteArrived(message(childB, "mid-turn"), wakes: true, childWorking) == nil)
        #expect(policy.noteArrived(note(childB, "b"), wakes: true, idle)
            == [note(childA, "a"), message(childB, "mid-turn"), note(childB, "b")])
    }

    /// A `wake_when_done: false` child's report doesn't wake, but the message
    /// it sent mid-turn does.
    @Test func aQuietChildsTurnEndReleasesItsOwnMessage() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(message(childA, "mid-turn"), wakes: true, childWorking) == nil)
        #expect(policy.noteArrived(note(childA, "a"), wakes: false, idle)
            == [note(childA, "a"), message(childA, "mid-turn")])
    }

    @Test func anInterruptedLastChildReleasesTheBatch() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "a"), wakes: true, childWorking) == nil)
        #expect(policy.noteArrived(note(childB, "stopped"), wakes: false, idle)
            == [note(childB, "stopped"), note(childA, "a")])
    }

    @Test func theParentsTurnEndWaitsForWorkingChildren() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "a"), wakes: true, parentWorking)
        #expect(policy.parentTurnFinished(interrupted: false, childWorking) == nil)
        #expect(policy.childrenChanged(idle) == [note(childA, "a")])
    }

    @Test func aChildThatStopsCountingReleasesTheBatch() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "a"), wakes: true, childWorking)
        #expect(policy.childrenChanged(childWorking) == nil)
        #expect(policy.hasWakingNotes)
        #expect(policy.childrenChanged(idle) == [note(childA, "a")])
        #expect(policy.childrenChanged(idle) == nil)
    }

    @Test func onlyHeldNotesNeverWake() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "held"), wakes: false, idle)
        #expect(policy.childrenChanged(idle) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == nil)
    }

    /// 30 minutes, as `workingLimit` sets.
    @Test func aChildWorkingPastTheLimitStopsHoldingWakes() {
        let now = Date()
        #expect(ChildSessionWakePolicy.holdsWakes(workingSince: now.addingTimeInterval(-29 * 60), now: now))
        #expect(!ChildSessionWakePolicy.holdsWakes(workingSince: now.addingTimeInterval(-30 * 60), now: now))
        #expect(ChildSessionWakePolicy.holdsWakes(workingSince: nil, now: now))
    }

    @Test func aHeldNoteKeepsOnlyTheLatestPerChildAndRidesTheNextTurn() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "old"), wakes: false, idle) == nil)
        #expect(policy.noteArrived(note(childA, "new"), wakes: false, idle) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == nil)
        #expect(policy.userWillSend().all == [note(childA, "new")])
        #expect(policy.isEmpty)
    }

    @Test func aWakeCarriesHeldNotesInFront() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "held"), wakes: false, idle)
        #expect(policy.noteArrived(note(childB, "wake"), wakes: true, idle) == [note(childA, "held"), note(childB, "wake")])
    }

    @Test func aWakingNoteReplacesThatChildsHeldOne() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "held"), wakes: false, idle)
        #expect(policy.noteArrived(note(childA, "wake"), wakes: true, idle) == [note(childA, "wake")])
    }

    @Test func aNewerReportReplacesThatChildsBatchedOne() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "old"), wakes: true, parentWorking) == nil)
        #expect(policy.noteArrived(note(childA, "new"), wakes: true, parentWorking) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == [note(childA, "new")])
    }

    @Test func aHeldReportReplacesThatChildsBatchedOne() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childB, "b"), wakes: true, parentWorking)
        _ = policy.noteArrived(note(childA, "old"), wakes: true, parentWorking)
        _ = policy.noteArrived(note(childA, "interrupted"), wakes: false, parentWorking)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == [note(childA, "interrupted"), note(childB, "b")])
    }

    @Test func notesTakenForAWithdrawnMessageGoBackAndCanStillWake() {
        var policy = ChildSessionWakePolicy()
        _ = policy.parentTurnFinished(interrupted: true, idle)
        _ = policy.noteArrived(note(childA, "held"), wakes: false, idle)
        _ = policy.noteArrived(message(childB, "wake"), wakes: true, idle)
        let taken = policy.userWillSend()
        #expect(policy.isEmpty)

        #expect(policy.notesPutBack(taken, parentWorking) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == [note(childA, "held"), message(childB, "wake")])
    }

    @Test func aWithdrawnReportYieldsToANewerOne() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "old"), wakes: false, idle)
        let taken = policy.userWillSend()
        _ = policy.noteArrived(note(childA, "new"), wakes: true, parentWorking)

        _ = policy.notesPutBack(taken, parentWorking)

        #expect(policy.parentTurnFinished(interrupted: false, idle) == [note(childA, "new")])
    }

    @Test func afterAnInterruptNotesWaitForTheUser() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.parentTurnFinished(interrupted: true, idle) == nil)
        #expect(policy.noteArrived(note(childA, "a"), wakes: true, idle) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == nil)
        #expect(policy.childrenChanged(idle) == nil)
        #expect(policy.userWillSend().all == [note(childA, "a")])
        #expect(policy.noteArrived(note(childB, "b"), wakes: true, idle) == [note(childB, "b")])
    }

    @Test func onlyTheUserOrTheParentEndsAnInterrupt() {
        var policy = ChildSessionWakePolicy()
        _ = policy.parentTurnFinished(interrupted: true, idle)
        let outside = ChildSessionWakePolicy.Note(childID: nil, text: "alert", kind: .fromOutside, quotaWindows: ["5h"])
        #expect(policy.noteArrived(outside, wakes: true, idle) == nil)
        #expect(policy.isInterrupted)
        #expect(policy.takeHeldFromOutside(parentIsLimited: true).isEmpty)

        policy.parentPutToWork()
        #expect(!policy.isInterrupted)
        #expect(policy.parentTurnFinished(interrupted: false, idle) == [outside])
        policy.parentCouldNotReach()
        #expect(policy.noteArrived(outside, wakes: true, idle) == nil)
    }

    @Test func thereIsNoCapOnWakes() {
        var policy = ChildSessionWakePolicy()
        for index in 0..<50 {
            #expect(policy.noteArrived(note(childA, "\(index)"), wakes: true, idle)?.count == 1)
        }
    }

    @Test func aChildsMessagesAreNeverReplaced() {
        var policy = ChildSessionWakePolicy()
        _ = policy.parentTurnFinished(interrupted: true, idle)
        _ = policy.noteArrived(message(childA, "first"), wakes: true, idle)
        _ = policy.noteArrived(note(childA, "report"), wakes: false, idle)
        _ = policy.noteArrived(message(childA, "second"), wakes: true, idle)
        _ = policy.noteArrived(note(childA, "newer report"), wakes: false, idle)

        #expect(policy.userWillSend().all == [
            note(childA, "newer report"), message(childA, "first"), message(childA, "second"),
        ])
    }

    @Test func aFailedWakeKeepsEveryMessageButOnlyTheNewerReport() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "newer report"), wakes: false, idle)

        policy.deliveryFailed([message(childA, "one"), note(childA, "old report"), message(childA, "two")])

        #expect(policy.userWillSend().all == [message(childA, "one"), message(childA, "two"), note(childA, "newer report")])
    }

    @Test func aNoteWaitsForTheUserOnlyWhenHeldOrInterrupted() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(message(childA, "batched"), wakes: true, parentWorking)
        #expect(!policy.waitsForUser(message(childA, "batched")))

        _ = policy.parentTurnFinished(interrupted: true, idle)
        #expect(policy.waitsForUser(message(childA, "batched")))
    }

    // MARK: - Messages while children work

    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func working(after seconds: TimeInterval) -> ChildSessionWakePolicy.Activity {
        .init(childIsWorking: true, now: start.addingTimeInterval(seconds))
    }

    @Test func aMessageWakesWhileASiblingWorksOnceTheDebounceEnds() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(message(childA, "ready"), wakes: true, working(after: 0)) == nil)
        #expect(policy.messageWakeDeadline == start.addingTimeInterval(ChildSessionWakePolicy.messageDebounce))
        #expect(policy.childrenChanged(working(after: 1.9)) == nil)
        #expect(policy.childrenChanged(working(after: 2)) == [message(childA, "ready")])
        #expect(policy.messageWakeDeadline == nil)
    }

    @Test func aBurstOfMessagesMakesOneWake() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(message(childA, "one"), wakes: true, working(after: 0))
        #expect(policy.noteArrived(message(childB, "two"), wakes: true, working(after: 1)) == nil)
        #expect(policy.noteArrived(message(childA, "three"), wakes: true, working(after: 1.5)) == nil)
        #expect(policy.childrenChanged(working(after: 2))
            == [message(childA, "one"), message(childB, "two"), message(childA, "three")])
    }

    @Test func aTurnReportStillWaitsForWorkingChildren() {
        var policy = ChildSessionWakePolicy()
        #expect(policy.noteArrived(note(childA, "done"), wakes: true, working(after: 0)) == nil)
        #expect(policy.messageWakeDeadline == nil)
        #expect(policy.childrenChanged(working(after: 600)) == nil)
        #expect(policy.childrenChanged(idle) == [note(childA, "done")])
    }

    @Test func waitingReportsRideAMessagesWake() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(note(childA, "done"), wakes: true, working(after: 0))
        _ = policy.noteArrived(note(childB, "held"), wakes: false, working(after: 1))
        _ = policy.noteArrived(message(childB, "ready"), wakes: true, working(after: 10))
        #expect(policy.childrenChanged(working(after: 12))
            == [note(childB, "held"), note(childA, "done"), message(childB, "ready")])
    }

    @Test func aWorkingParentHoldsAMessageUntilItsTurnEnds() {
        var policy = ChildSessionWakePolicy()
        let parentAndChild = { (seconds: TimeInterval) in
            ChildSessionWakePolicy.Activity(parentIsWorking: true, childIsWorking: true, now: self.start.addingTimeInterval(seconds))
        }
        #expect(policy.noteArrived(message(childA, "ready"), wakes: true, parentAndChild(0)) == nil)
        #expect(policy.childrenChanged(parentAndChild(30)) == nil)
        #expect(policy.parentTurnFinished(interrupted: false, working(after: 30)) == [message(childA, "ready")])
    }

    @Test func anInterruptedParentHoldsAMessageForTheUser() {
        var policy = ChildSessionWakePolicy()
        _ = policy.parentTurnFinished(interrupted: true, idle)
        _ = policy.noteArrived(message(childA, "ready"), wakes: true, working(after: 0))
        #expect(policy.childrenChanged(working(after: 5)) == nil)
        #expect(policy.waitsForUser(message(childA, "ready")))
        #expect(policy.userWillSend().all == [message(childA, "ready")])
    }

    @Test func aWithdrawnMessageWaitsAFreshDebounce() {
        var policy = ChildSessionWakePolicy()
        _ = policy.noteArrived(message(childA, "ready"), wakes: true, .init(parentIsWorking: true, now: start))
        let taken = policy.userWillSend()
        #expect(policy.notesPutBack(taken, working(after: 60)) == nil)
        #expect(policy.childrenChanged(working(after: 61)) == nil)
        #expect(policy.childrenChanged(working(after: 62)) == [message(childA, "ready")])
    }
}
