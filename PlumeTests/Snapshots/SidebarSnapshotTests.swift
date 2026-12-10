import AppKit
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct SidebarSnapshotTests {
    /// 2026-01-01 12:00 UTC.
    private static let now = Date(timeIntervalSince1970: 1_767_268_800)

    @Test func statusBadges() {
        // `.working` animates off the clock, so it has no stable frame.
        let statuses = TaskStatus.allCases.filter { $0 != .working }
        let view = VStack(alignment: .leading, spacing: 6) {
            ForEach(statuses, id: \.self) { status in
                HStack(spacing: 8) {
                    StatusBadge(status: status, glyphWidth: 16, showsRestingGlyph: true)
                    Text(status.label).font(.system(size: 13))
                }
            }
            HStack(spacing: 8) {
                StatusBadge(status: .awaitingReply, isUnread: true, glyphWidth: 16)
                Text("Unread").font(.system(size: 13))
            }
        }
        .padding(12)
        expectSnapshot(of: view, named: "statusBadges")
    }

    @Test func pullRequestChips() {
        let failing = CheckContext(name: "build", status: "FAILURE")
        let passing = CheckContext(name: "build", status: "SUCCESS")
        let pending = CheckContext(name: "build", status: "IN_PROGRESS")
        let states: [PullRequestFetchState] = [
            .pullRequest(PullRequest(number: 128, state: .open, isDraft: false, checkContexts: [passing])),
            .pullRequest(PullRequest(number: 131, state: .open, isDraft: true, checkContexts: [pending])),
            .pullRequest(PullRequest(number: 97, state: .open, isDraft: false, reviewDecision: .changesRequested, hasReviewers: true, checkContexts: [failing])),
            .pullRequest(PullRequest(number: 140, state: .open, isDraft: false, reviewDecision: .approved, hasReviewers: true, checkContexts: [passing])),
            .pullRequest(PullRequest(number: 88, state: .open, isDraft: false, hasMergeConflict: true)),
            .pullRequest(PullRequest(number: 64, state: .merged, isDraft: false)),
            .pullRequest(PullRequest(number: 51, state: .closed, isDraft: false)),
        ]
        let view = VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(states.enumerated()), id: \.offset) { _, state in
                // An explicit size keeps the chip off the system's preferred
                // caption size, which follows the developer's text settings.
                PullRequestChip(state: state, forge: .github, font: .system(size: 10), fontSize: 10)
            }
        }
        .padding(12)
        expectSnapshot(of: view, named: "pullRequestChips")
    }

    @Test func quotaRow() throws {
        let suite = "SidebarSnapshotTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults, domainName: suite)
        let quota = QuotaStore(now: Self.now)
        quota.record(
            RateLimitInfo(
                fiveHour: .init(utilization: 0.42, resetsAt: Self.now.addingTimeInterval(3 * 3600 + 20 * 60)),
                sevenDay: .init(utilization: 0.87, resetsAt: Self.now.addingTimeInterval(4 * 86400)),
                isUsingOverage: false
            ),
            at: Self.now
        )
        let poller = ClaudeUsagePoller(store: quota, settings: settings, fetch: { _ in .failed }, canPoll: false)
        expectHostedSnapshot(of: SidebarQuotaRow(quota: quota, settings: settings, poller: poller), named: "quotaRow", width: 240)
        #expect(quota.now == Self.now, "the row's ticker moved the clock mid-snapshot")
    }

    /// A composition of the real row pieces with presentable fake data, not
    /// the real `SidebarView`, which needs a store and live sessions.
    @Test func sidebarTasks() {
        expectHostedSnapshot(of: SampleSidebar(), named: "sidebarTasks", width: 240)
    }
}

private struct SampleSidebar: View {
    @Environment(\.theme) private var theme

    struct Row: Identifiable {
        let id: String
        let icon: String
        let status: TaskStatus
        var isUnread = false
        var isSelected = false
        let project: String
        var pullRequest: PullRequest?
    }

    static let rows: [Row] = [
        Row(id: "Fix login redirect", icon: "person.badge.key", status: .questionAsked, project: "web-app",
            pullRequest: PullRequest(number: 412, state: .open, isDraft: false, checkContexts: [CheckContext(name: "ci", status: "SUCCESS")])),
        Row(id: "Speed up cold start", icon: "bolt", status: .awaitingReply, isUnread: true, isSelected: true, project: "ios"),
        Row(id: "Dark mode polish", icon: "moon", status: .planApproval, project: "design-system",
            pullRequest: PullRequest(number: 87, state: .open, isDraft: true)),
        Row(id: "Migrate to Swift 6", icon: "swift", status: .permissionNeeded, project: "core"),
        Row(id: "Release notes", icon: "doc.text", status: .done, project: "docs",
            pullRequest: PullRequest(number: 63, state: .merged, isDraft: false)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("In progress").sidebarSectionHeader()
            ForEach(Self.rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        SidebarIconTitle(
                            icon: Image(systemName: row.icon).emphasis(.primary),
                            iconMinWidth: SidebarMetrics.taskIconMinWidth,
                            spacing: 5
                        ) {
                            Text(row.id).lineLimit(1)
                        }
                        HStack(spacing: 6) {
                            Text(row.project)
                            if let pullRequest = row.pullRequest {
                                PullRequestChip(state: .pullRequest(pullRequest), emphasis: .secondary, forge: .github, font: .system(size: 10), fontSize: 10)
                            }
                        }
                        .font(.system(size: 10))
                        .emphasis(.secondary)
                    }
                    Spacer(minLength: 0)
                    StatusBadge(status: row.status, isUnread: row.isUnread)
                }
                .padding(.vertical, 2)
                // The fill's own default reads the developer's accent setting.
                .sidebarRow(isSelected: row.isSelected, washTint: theme.colors.selection)
            }
        }
        .font(.system(size: 13))
        .padding(.vertical, 8)
    }
}
