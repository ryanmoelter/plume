import SwiftUI

/// A working Linear issue under a task's name: logo, state glyph, title,
/// identifier, then its pull requests as chips. The title gives way first,
/// so the identifier and the chips always show.
struct LinearIssueLine: View {
    let identifier: String
    let state: LinearIssueFetchState?
    var requests: [InfoPanePullRequestItem] = []
    /// The agent header the line sits under, which tells a driver apart the
    /// same issue under two agents.
    var owner: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            LinearLogo(size: 10)
                .emphasis(.secondary)
            if let issue = state?.issue {
                LinearIssueGlyph(issue, changeKey: identifier)
                    .font(.caption)
                    .imageScale(.small)
                FadeWipeText(issue.title, key: identifier) {
                    Text($0)
                        .font(.caption)
                        .emphasis(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Text(identifier)
                .font(.caption)
                .emphasis(.secondary)
                .lineLimit(1)
                .fixedSize()
            if state?.issue == nil, let word = TaskRowDetails.linearStatusWord(state) {
                Text(word)
                    .font(.caption)
                    .emphasis(.subtle)
                    .lineLimit(1)
            }
            if case .stale(_, let reason) = state {
                Image(systemName: "exclamationmark.circle")
                    .font(.caption)
                    .imageScale(.small)
                    .emphasis(.secondary)
                    .help(reason)
            }
            SidebarRequestChips(requests: requests, issue: identifier)
        }
        .animation(AgentGroupBar.fade, value: requests.map(\.id))
        .help(state?.issue.map { "\($0.stateName): \($0.title)" } ?? "")
        .plumeID(
            AccessibilityID.taskLinearIssueLine,
            label: owner.map { "\(identifier) · \($0)" } ?? identifier,
            value: owner.map { "agent: \($0)" }
        )
    }
}
