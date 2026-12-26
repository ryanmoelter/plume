import Foundation
import Testing
@testable import Plume

struct LinearBrowserFixtureTests {
    @Test func filtersAreDeterministicAndIncludeClosedIssues() async throws {
        let fixture = LinearBrowserFixture(scenario: "standard")
        let cycle = try await fixture.issues(filter: .currentCycle)
        let assigned = try await fixture.issues(filter: .assignedToMe)
        #expect(cycle.map(\.id) == ["APP-123", "APP-122", "APP-121", "APP-120"])
        #expect(assigned.map(\.id) == ["APP-123", "APP-120", "APP-119"])
        let another = LinearBrowserFixture(scenario: "standard")
        let initial = try await another.issues(filter: .currentCycle)
        #expect(initial == cycle)
    }

    @Test func longListExtendsTheStandardCycleWithOpenableRows() async throws {
        let standard = try await LinearBrowserFixture(scenario: "standard").issues(filter: .currentCycle)
        let fixture = LinearBrowserFixture(scenario: "long-list")
        let cycle = try await fixture.issues(filter: .currentCycle)
        #expect(cycle.count == 44)
        #expect(cycle.prefix(standard.count).map(\.issue) == standard.map(\.issue))
        #expect(Set(cycle.map(\.updatedAt)).count == cycle.count)
        let last = try #require(cycle.last)
        #expect(last.id == "APP-239")
        let detail = try await fixture.detail(issueID: last.id)
        #expect(detail.row == last)
    }

    @Test func changesSurviveRefetchAndAffectMembership() async throws {
        let fixture = LinearBrowserFixture(scenario: "standard")
        _ = try await fixture.update(issueID: "APP-123", change: .state("done"))
        _ = try await fixture.update(issueID: "APP-123", change: .priority(1))
        _ = try await fixture.update(issueID: "APP-123", change: .assignee(nil))
        let assigned = try await fixture.issues(filter: .assignedToMe)
        #expect(!assigned.contains { $0.id == "APP-123" })
        _ = try await fixture.update(issueID: "APP-123", change: .assignee("sam"))
        let comment = try await fixture.comment(issueID: "APP-123", body: "Verified the fix.")
        let detail = try await fixture.detail(issueID: "APP-123")
        #expect(detail.row.issue.stateType == .completed)
        #expect(detail.row.issue.assigneeName == "Sam Ellis")
        #expect(detail.row.priority == 1)
        #expect(detail.comments.last == comment)
        #expect(detail.activity.suffix(4).map(\.action) == [
            "moved from In Progress to Done", "set priority to Urgent", "removed the assignee", "assigned this to Sam Ellis"
        ])
        #expect(detail.projectIcon == "Cpu")
        #expect(detail.related.map(\.id) == ["APP-122", "APP-121"])
        let related = try await fixture.detail(issueID: "APP-122")
        #expect(related.related.first == detail.row)
    }

    @Test func aRemoteCommentArrivesOnTheNextRead() async throws {
        let fixture = LinearBrowserFixture(scenario: "standard", remoteComment: "Reopened")
        let first = try await fixture.detail(issueID: "APP-123")
        let second = try await fixture.detail(issueID: "APP-123")
        #expect(first.comments.count == 1)
        #expect(second.comments.last?.body == "Reopened")
    }

    @Test func teamEstimateScalesRespectZeroAndExtensions() async throws {
        let standard = try await LinearBrowserFixture(scenario: "standard").detail(issueID: "APP-123")
        #expect(standard.estimates.map(\.name) == ["0", "XS", "S", "M", "L", "XL", "XXL", "XXXL"])
        #expect(standard.estimates.map(\.value) == [0, 1, 2, 3, 5, 8, 13, 21])
        #expect(standard.estimateName == "M")
        let fibonacci = LinearBrowserFixture(scenario: "fibonacci")
        let numeric = try await fibonacci.detail(issueID: "APP-123")
        #expect(numeric.estimates.map(\.name) == ["1", "2", "3", "5", "8"])
        #expect(numeric.estimateName == "3")
        for value in [0.0, 13.0] {
            await #expect(throws: LinearError.self) { try await fibonacci.update(issueID: "APP-123", change: .estimate(value)) }
        }
        let disabled = LinearBrowserFixture(scenario: "no-estimates")
        let detail = try await disabled.detail(issueID: "APP-123")
        #expect(detail.estimates.isEmpty)
        await #expect(throws: LinearError.self) { try await disabled.update(issueID: "APP-123", change: .estimate(2)) }
        let linear = LinearBrowserEstimate.choices(type: "linear", extended: true, allowZero: false)
        #expect(linear.map(\.value) == [1, 2, 3, 4, 5, 6, 7])
    }

    @Test func editsAndClearsKeepPropertiesIndependent() async throws {
        let fixture = LinearBrowserFixture(scenario: "standard")
        let id = "APP-123"
        var detail = try await fixture.detail(issueID: id)
        detail.row = try await fixture.update(issueID: id, change: .estimate(0))
        #expect(detail.estimateName == "0")
        detail.row = try await fixture.update(issueID: id, change: .project("desktop"))
        #expect(detail.projectIcon == "Monitor")
        #expect(detail.projectColor == "#4765D6")
        detail.row = try await fixture.update(issueID: id, change: .cycle("c25"))
        #expect(!detail.row.inCurrentCycle)
        #expect(detail.row.cycle == "Cycle 25")
        let current = try await fixture.issues(filter: .currentCycle)
        #expect(!current.contains { $0.id == id })
        detail.row = try await fixture.update(issueID: id, change: .addLabel("design"))
        detail.row = try await fixture.update(issueID: id, change: .removeLabel("bug"))
        #expect(detail.selectedLabels.map(\.id) == ["mac", "design"])
        detail.row = try await fixture.update(issueID: id, change: .dueDate("2028-02-29"))
        let reloaded = try await fixture.detail(issueID: id)
        #expect(reloaded.row == detail.row)
        #expect(reloaded.row.issue.dueDate == "2028-02-29")
        #expect(reloaded.activity.suffix(6).map(\.action) == [
            "set estimate to 0", "moved to Desktop", "moved to Cycle 25",
            "added Design", "removed Bug", "set due date to 2028-02-29"
        ])
        for change in [LinearBrowserChange.estimate(nil), .cycle(nil), .project(nil), .dueDate(nil)] {
            _ = try await fixture.update(issueID: id, change: change)
        }
        let cleared = try await fixture.detail(issueID: id)
        #expect(cleared.estimateName == nil)
        #expect(cleared.row.cycleID == nil)
        #expect(cleared.projectIcon == nil)
        #expect(cleared.row.projectID == nil)
        #expect(cleared.row.issue.dueDate == nil)
        #expect(cleared.row.labelIDs == ["mac", "design"])
    }

    @Test func invalidChangesLeaveTheIssueIntact() async throws {
        let fixture = LinearBrowserFixture(scenario: "standard")
        let first = try await fixture.detail(issueID: "APP-123")
        let invalid: [LinearBrowserChange] = [
            .state("missing"), .assignee("missing"), .priority(5), .project("missing"), .cycle("missing"),
            .estimate(4), .addLabel("missing"), .removeLabel("missing"), .dueDate("2027-02-29")
        ]
        for change in invalid {
            await #expect(throws: LinearError.self) { try await fixture.update(issueID: "APP-123", change: change) }
        }
        await #expect(throws: LinearError.self) { try await fixture.detail(issueID: "missing") }
        await #expect(throws: LinearError.self) { try await fixture.comment(issueID: "APP-123", body: " ") }
        let second = try await fixture.detail(issueID: "APP-123")
        #expect(first == second)
    }

    @Test func failureScenarios() async throws {
        let empty = try await LinearBrowserFixture(scenario: "empty").issues(filter: .currentCycle)
        #expect(empty.isEmpty)
        let error = LinearBrowserFixture(scenario: "error")
        await #expect(throws: LinearError.self) { try await error.issues(filter: .assignedToMe) }
        let readOnly = LinearBrowserFixture(scenario: "read-only")
        await #expect(throws: LinearError.self) { try await readOnly.comment(issueID: "APP-123", body: "Test") }
        await #expect(throws: LinearError.self) { try await readOnly.update(issueID: "APP-123", change: .priority(1)) }
        let row = try await readOnly.detail(issueID: "APP-123")
        #expect(row.row.priority == 2)
        #expect(row.comments.count == 1)
    }

    @MainActor
    @Test func aSeededLinkOpensInATab() async throws {
        let store = LinearStore(cacheDirectory: nil)
        let fixture = LinearBrowserFixture(scenario: "standard")
        store.browserFixture = fixture
        let issue = LinearIssue(
            identifier: "PLUME-210", title: "Edit notes while offline", url: "https://linear.app/studio/issue/PLUME-210",
            stateName: "In Progress", stateType: .started, stateColor: "#f2c94c", assigneeName: nil, teamKey: "PLUME"
        )
        store.seedFixture(identifier: issue.identifier, state: .issue(issue))
        await store.settle()
        let target = try #require(store.issueTabTarget(identifier: issue.identifier, url: URL(string: issue.url)!))
        #expect(target.lastStatus?.name == "In Progress")
        let detail = try await fixture.detail(issueID: target.issueID)
        #expect(detail.row.issue.title == issue.title)
        let cycle = try await fixture.issues(filter: .currentCycle)
        #expect(cycle.map(\.id) == ["APP-123", "APP-122", "APP-121", "APP-120"])
    }
}
