import Testing
import Foundation
@testable import Plume

/// Arrow-key stepping, which the sidebar took over from `List` when the rows
/// disabled its selection.
@MainActor
struct SidebarKeyboardNavigationTests {
    private let a = UUID(), b = UUID(), c = UUID()
    private var ordered: [UUID] { [a, b, c] }

    @Test func downMovesToTheNextTask() {
        #expect(SidebarKeyboardNavigation.destination(from: a, in: ordered, offset: 1) == b)
    }

    @Test func upMovesToThePreviousTask() {
        #expect(SidebarKeyboardNavigation.destination(from: c, in: ordered, offset: -1) == b)
    }

    /// Staying put at the ends, rather than wrapping, is what `List` did.
    @Test func theEndsDoNotWrap() {
        #expect(SidebarKeyboardNavigation.destination(from: c, in: ordered, offset: 1) == nil)
        #expect(SidebarKeyboardNavigation.destination(from: a, in: ordered, offset: -1) == nil)
    }

    @Test func nothingSelectedSelectsTheFirstTask() {
        #expect(SidebarKeyboardNavigation.destination(from: nil, in: ordered, offset: 1) == a)
        #expect(SidebarKeyboardNavigation.destination(from: nil, in: ordered, offset: -1) == a)
    }

    /// A selection for a task that is gone (deleted, archived, filtered out).
    @Test func anUnknownSelectionFallsBackToTheFirstTask() {
        #expect(SidebarKeyboardNavigation.destination(from: UUID(), in: ordered, offset: 1) == a)
    }

    @Test func upFromTheFirstTaskLandsOnIssues() {
        let entries = SidebarKeyboardNavigation.entries(taskIDs: ordered, showsReviews: false, showsIssues: true)
        #expect(SidebarKeyboardNavigation.destination(from: .task(a), in: entries, offset: -1) == .issues)
    }

    @Test func upFromHomeStaysPut() {
        let entries = SidebarKeyboardNavigation.entries(taskIDs: ordered, showsReviews: false, showsIssues: true)
        #expect(SidebarKeyboardNavigation.destination(from: .home, in: entries, offset: -1) == nil)
    }

    @Test func downFromHomeLandsOnIssuesWhileReviewsIsHidden() {
        let entries = SidebarKeyboardNavigation.entries(taskIDs: ordered, showsReviews: false, showsIssues: true)
        #expect(SidebarKeyboardNavigation.destination(from: .home, in: entries, offset: 1) == .issues)
        #expect(SidebarKeyboardNavigation.destination(from: .issues, in: entries, offset: 1) == .task(a))
    }

    @Test func nothingSelectedSelectsHome() {
        let entries = SidebarKeyboardNavigation.entries(taskIDs: ordered, showsReviews: false, showsIssues: true)
        #expect(SidebarKeyboardNavigation.destination(from: nil, in: entries, offset: 1) == .home)
    }

    @Test func reviewsSitsBetweenHomeAndIssuesWhileItShows() {
        let entries = SidebarKeyboardNavigation.entries(taskIDs: ordered, showsReviews: true, showsIssues: true)
        #expect(entries == [.home, .reviews, .issues, .task(a), .task(b), .task(c)])
        #expect(SidebarKeyboardNavigation.destination(from: .home, in: entries, offset: 1) == .reviews)
        #expect(SidebarKeyboardNavigation.destination(from: .issues, in: entries, offset: -1) == .reviews)
    }

    @Test func aHiddenReviewsEntryIsSkipped() {
        let entries = SidebarKeyboardNavigation.entries(taskIDs: ordered, showsReviews: false, showsIssues: true)
        #expect(!entries.contains(.reviews))
    }

    @Test func reviewsFallsBackToHomeWhileTheLabIsOff() {
        #expect(SidebarSelection.reviews.available(reviewsEnabled: false, issuesEnabled: true) == .home)
        #expect(SidebarSelection.reviews.available(reviewsEnabled: true, issuesEnabled: true) == .reviews)
        #expect(SidebarSelection.task(a).available(reviewsEnabled: false, issuesEnabled: true) == .task(a))
    }

    @Test func homeLeadsEvenWithNoTasks() {
        #expect(SidebarKeyboardNavigation.entries(taskIDs: [], showsReviews: false, showsIssues: true) == [.home, .issues])
    }

    @Test func anEmptySidebarHasNowhereToGo() {
        #expect(SidebarKeyboardNavigation.destination(from: nil, in: [UUID](), offset: 1) == nil)
    }
}
