import Foundation
import Testing
@testable import Plume

/// The pull request chip's single icon, in the same priority as the Info
/// Pane's row (`PullRequestRowContent.leadingWithoutChecks`): finished >
/// draft > review decision > open.
struct ReferenceChipIconTests {
    private func symbol(_ icon: ReferenceChipIcon) -> String? {
        if case .symbol(let name) = icon.glyph { return name }
        return nil
    }

    @Test func mergedWinsOverEveryOtherSignal() {
        let icon = ReferenceChipIcon.pullRequest(
            number: 1, state: .merged, isDraft: true, reviewDecision: .changesRequested, hasReviewers: true
        )
        #expect(symbol(icon) == "arrow.trianglehead.pull")
        #expect(icon.tint == .merged)
    }

    @Test func closedWinsOverReview() {
        let icon = ReferenceChipIcon.pullRequest(number: 1, state: .closed, isDraft: false, reviewDecision: .approved)
        #expect(symbol(icon) == "nosign")
        #expect(icon.tint == .danger)
    }

    @Test func draftWinsOverReview() {
        let icon = ReferenceChipIcon.pullRequest(number: 1, state: .open, isDraft: true, reviewDecision: .approved)
        #expect(symbol(icon) == "circle.dashed")
        #expect(icon.tint == .neutral)
    }

    @Test func approvedShowsASuccessMark() {
        let icon = ReferenceChipIcon.pullRequest(number: 1, state: .open, isDraft: false, reviewDecision: .approved)
        #expect(symbol(icon) == "person.fill.checkmark")
        #expect(icon.tint == .success)
    }

    @Test func changesRequestedShowsADangerMark() {
        let icon = ReferenceChipIcon.pullRequest(number: 1, state: .open, isDraft: false, reviewDecision: .changesRequested)
        #expect(symbol(icon) == "person.fill.xmark")
        #expect(icon.tint == .danger)
    }

    @Test func awaitingReviewShowsWhenSomeoneWasAsked() {
        let icon = ReferenceChipIcon.pullRequest(number: 1, state: .open, isDraft: false, hasReviewers: true)
        #expect(symbol(icon) == "person.badge.clock")
        #expect(icon.tint == .neutral)
    }

    @Test func noReviewersFallsBackToOpen() {
        let icon = ReferenceChipIcon.pullRequest(number: 1, state: .open, isDraft: false)
        #expect(symbol(icon) == "inset.filled.circle")
        #expect(icon.tint == .neutral)
    }
}
