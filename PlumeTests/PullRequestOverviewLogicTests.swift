import Foundation
import Testing
@testable import Plume

struct LabelPillStyleTests {
    private let darkGround = HexRGB(red: 0.12, green: 0.12, blue: 0.12)
    private let lightGround = HexRGB(red: 1, green: 1, blue: 1)

    @Test(arguments: ["a2eeef", "5319e7", "fbca04", "0e8a16", "d73a4a", "000000", "ffffff"])
    func textReadsAgainstItsFillInBothAppearances(hex: String) throws {
        let label = try #require(HexRGB(hex: hex))
        for (ground, isDark) in [(darkGround, true), (lightGround, false)] {
            let fill = LabelPillStyle.mix(ground, label, fraction: LabelPillStyle.fillOpacity(isDark: isDark))
            let text = LabelPillStyle.textColor(for: label, background: ground, isDark: isDark)
            #expect(LabelPillStyle.contrast(text, fill) >= LabelPillStyle.minimumContrast)
        }
    }

    @Test func aLabelThatAlreadyReadsKeepsItsOwnColor() throws {
        let yellow = try #require(HexRGB(hex: "fbca04"))
        #expect(LabelPillStyle.textColor(for: yellow, background: darkGround, isDark: true) == yellow)
    }

    @Test func aDarkLabelIsLightenedOnADarkGround() throws {
        let purple = try #require(HexRGB(hex: "5319e7"))
        let text = LabelPillStyle.textColor(for: purple, background: darkGround, isDark: true)
        #expect(text.relativeLuminance > purple.relativeLuminance)
    }
}

struct TimelineEventPhraseTests {
    private let ryan = PullRequestDetail.Actor(login: "ryan")
    private let label = PullRequestDetail.Label(id: "L", name: "bug", colorHex: "d73a4a")

    private func phrase(_ kind: PullRequestDetail.Event.Kind) -> TimelineEventPhrase {
        TimelineEventPhrase.phrase(for: PullRequestDetail.Event(id: "E", actor: ryan, date: .now, kind: kind))
    }

    @Test func labelEventsCarryTheirLabel() {
        #expect(phrase(.labeled(label)) == TimelineEventPhrase(symbol: "tag", verb: "added", label: label))
        #expect(phrase(.unlabeled(label)).verb == "removed")
    }

    @Test func assigningYourselfReadsAsSelfAssigned() {
        #expect(phrase(.assigned("ryan")).verb == "self-assigned this")
        #expect(phrase(.assigned("sam")) == TimelineEventPhrase(symbol: "person", verb: "assigned", object: "sam"))
    }

    @Test func objectsNameBothSidesOfAChange() {
        #expect(phrase(.renamed(from: "Old", to: "New")).object == "Old → New")
        #expect(phrase(.forcePushed(before: "abc1234", after: "def5678")).object == "abc1234 → def5678")
        #expect(phrase(.merged(into: "main")) == TimelineEventPhrase(symbol: "arrow.trianglehead.pull", verb: "merged this into", object: "main"))
    }

    @Test func anUnknownEventReadsAsItsTypeName() {
        #expect(phrase(.other("HeadRefDeletedEvent")).verb == "head ref deleted")
    }
}

struct TimelineRowTests {
    private let ryan = PullRequestDetail.Actor(login: "ryan")
    private let sam = PullRequestDetail.Actor(login: "sam")
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func event(
        _ id: String, _ actor: PullRequestDetail.Actor, at seconds: TimeInterval, _ kind: PullRequestDetail.Event.Kind = .closed
    ) -> PullRequestDetail.TimelineItem {
        .event(PullRequestDetail.Event(id: id, actor: actor, date: start.addingTimeInterval(seconds), kind: kind))
    }

    @Test func aCloseAfterAMergeDrops() {
        let rows = TimelineRow.rows([event("m", ryan, at: 0, .merged(into: "main")), event("c", ryan, at: 0)])
        #expect(rows.map(\.id) == ["events:m"])
        if case .events(let run) = rows[0] { #expect(run.map(\.id) == ["m"]) }
    }

    @Test func anUndoneChangeDropsWithItsUndo() {
        let bug = PullRequestDetail.Label(id: "L", name: "bug", colorHex: "d73a4a")
        let ui = PullRequestDetail.Label(id: "U", name: "ui", colorHex: "000000")
        let rows = TimelineRow.rows([
            event("a", ryan, at: 0, .labeled(bug)), event("b", ryan, at: 1, .labeled(ui)),
            event("c", ryan, at: 2, .unlabeled(bug)), event("d", ryan, at: 3, .assigned("sam")),
            event("e", ryan, at: 4, .unassigned("sam")),
        ])
        if case .events(let run) = rows.first { #expect(run.map(\.id) == ["b"]) } else { Issue.record("no events") }

        let undone = TimelineRow.rows([event("a", ryan, at: 0, .reviewRequested("sam")), event("b", ryan, at: 1, .reviewRequestRemoved("sam"))])
        #expect(undone.isEmpty)
    }

    @Test func oneActorsEventsWithinAMinuteShareALine() {
        let rows = TimelineRow.rows([
            event("a", ryan, at: 0), event("b", ryan, at: 30), event("c", ryan, at: 200), event("d", sam, at: 210),
        ])
        #expect(rows.map(\.id) == ["events:a", "events:c", "events:d"])
        if case .events(let first) = rows[0] { #expect(first.map(\.id) == ["a", "b"]) }
    }

    @Test func anItemBetweenEventsBreaksTheRun() {
        let comment = PullRequestDetail.TimelineItem.comment(PullRequestDetail.Comment(
            id: "c", author: ryan, body: "", createdAt: start, isMinimized: false, viewerDidAuthor: false
        ))
        let rows = TimelineRow.rows([event("a", ryan, at: 0), comment, event("b", ryan, at: 1)])
        #expect(rows.map(\.id) == ["events:a", "c", "events:b"])
    }
}

struct DiffHunkTailTests {
    @Test func keepsTheLastLinesWithoutTheHeader() {
        let hunk = "@@ -1,8 +1,8 @@\n a\n b\n-c\n+C\n d\n e\n f"
        let lines = DiffHunkTail.lines(hunk)
        #expect(lines.count == 6)
        #expect(lines.first == DiffHunkTail.Line(kind: .context, text: "b"))
        #expect(lines[1] == DiffHunkTail.Line(kind: .removed, text: "c"))
        #expect(lines[2] == DiffHunkTail.Line(kind: .added, text: "C"))
        #expect(lines.last == DiffHunkTail.Line(kind: .context, text: "f"))
    }

    @Test func aShortHunkKeepsEveryLine() {
        #expect(DiffHunkTail.lines("@@ -130,4 +130,3 @@\n-            \"--no-ext-diff\",") == [
            DiffHunkTail.Line(kind: .removed, text: "            \"--no-ext-diff\","),
        ])
    }

    @Test func noHunkHasNoLines() {
        #expect(DiffHunkTail.lines(nil).isEmpty)
        #expect(DiffHunkTail.lines("@@ -1 +1 @@").isEmpty)
    }
}

struct ReviewThreadLocationTests {
    @Test func locationNamesTheLinesOrTheOriginalLine() throws {
        let threads = PullRequestDetail.fixture.threads
        #expect(threads[0].locationText == "Sources/Greeter/Greeter.swift:89-90")
        #expect(threads[1].locationText == "scripts/release.py:14")
        #expect(threads[2].locationText == "Sources/Greeter/Farewell.swift:8")
        #expect(threads.map(\.plumeStateValue) == ["open", "outdated", "resolved", "open", "open"])
    }
}

struct ReviewStatePresentationTests {
    @Test func eachStateHasItsTintAndVerb() {
        #expect(ReviewStatePresentation.glyph(PullRequestDetail.Review.State.approved).tint == .success)
        #expect(ReviewStatePresentation.glyph(PullRequestDetail.Review.State.changesRequested).tint == .danger)
        #expect(ReviewStatePresentation.glyph(PullRequestDetail.Review.State.commented).tint == .neutral)
        #expect(ReviewStatePresentation.glyph(PullRequestDetail.Review.State.dismissed).isDim)
        #expect(ReviewStatePresentation.verb(.approved) == "approved these changes")
        #expect(ReviewStatePresentation.plumeValue(.changesRequested) == "changesRequested")
    }
}

struct ChecksSummaryTests {
    @Test func countsTheLatestRunOfEachCheck() {
        let early = Date(timeIntervalSince1970: 0)
        let late = Date(timeIntervalSince1970: 100)
        let summary = ChecksSummary([
            CheckContext(name: "build", status: "FAILURE", startedAt: early),
            CheckContext(name: "build", status: "SUCCESS", startedAt: late),
            CheckContext(name: "lint", status: "SKIPPED", startedAt: early),
            CheckContext(name: "test", status: "IN_PROGRESS", startedAt: early),
        ])
        #expect(summary.total == 3)
        #expect(summary.passed == 1)
        #expect(summary.skipped == 1)
        #expect(summary.pending == 1)
        #expect(summary.rollup == .pending)
        #expect(summary.countText == "2 of 3 checks passed")
        #expect(summary.headline == "Some checks haven't completed yet")
    }

    @Test func noChecksSaysSo() {
        let summary = ChecksSummary([])
        #expect(summary.rollup == .none)
        #expect(summary.countText == "No checks are configured")
    }
}

struct MergeBoxStateTests {
    private var detail: PullRequestDetail { .fixture }

    @Test func anOpenMergeablePullRequestCanMerge() {
        var detail = detail
        detail.mergeStateStatus = .clean
        detail.reviewDecision = .approved
        let state = MergeBoxState(detail)
        #expect(state.canMerge)
        #expect(state.disabledReason == nil)
        #expect(state.banner == nil)
        #expect(state.methods == [.squash, .merge, .rebase])
        #expect(state.mergeLine == MergeBoxState.StatusLine(text: "No conflicts with the base branch", tone: .success))
        #expect(state.reviewLine.tone == .success)
        #expect(state.canClose)
        #expect(!state.canReopen)
    }

    @Test func aConflictBlocksMergingWithAReason() {
        var detail = detail
        detail.mergeability = .conflicting
        let state = MergeBoxState(detail)
        #expect(!state.canMerge)
        #expect(state.disabledReason?.contains("conflicts") == true)
        #expect(state.mergeLine?.tone == .danger)
    }

    @Test func aDraftCannotMerge() {
        var detail = detail
        detail.isDraft = true
        #expect(MergeBoxState(detail).disabledReason?.contains("draft") == true)
    }

    @Test func withoutPermissionMergingIsDisabled() {
        var detail = detail
        detail.viewer.canMerge = false
        let state = MergeBoxState(detail)
        #expect(!state.canMerge)
        #expect(state.disabledReason?.contains("permission") == true)
    }

    @Test func aMergedPullRequestShowsItsBanner() {
        var detail = detail
        detail.state = .merged
        let state = MergeBoxState(detail)
        #expect(state.banner == .merged)
        #expect(!state.canMerge && !state.canClose && !state.canReopen)
        #expect(state.mergeLine == nil)
    }

    @Test func aClosedPullRequestCanReopen() {
        var detail = detail
        detail.state = .closed
        let state = MergeBoxState(detail)
        #expect(state.banner == .closed)
        #expect(state.canReopen)
    }

    @Test func withNoDecisionTheReviewLineCountsWaitingReviewers() {
        var detail = detail
        detail.reviewDecision = .none
        #expect(MergeBoxState(detail).reviewLine == MergeBoxState.StatusLine(text: "Waiting on 2 reviewers", tone: .warning))
    }
}

struct UnattachedThreadTests {
    @Test func threadsNoReviewNamesAreUnattached() {
        var detail = PullRequestDetail.fixture
        #expect(detail.unattachedThreads.isEmpty)
        detail.timeline.removeAll { if case .review = $0 { return true } else { return false } }
        #expect(detail.unattachedThreads.count == 5)
    }
}
