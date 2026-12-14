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

    @Test func invalidChangesLeaveTheIssueIntact() async throws {
        let fixture = LinearBrowserFixture(scenario: "standard")
        let first = try await fixture.detail(issueID: "APP-123")
        for change in [LinearBrowserChange.state("missing"), .assignee("missing"), .priority(5)] {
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
}
