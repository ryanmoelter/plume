import SwiftUI

/// A working Linear issue under a task's name: its status, title and
/// identifier, over its pull requests as chips.
struct LinearIssueLine: View {
    let identifier: String
    let state: LinearIssueFetchState?
    var requests: [InfoPanePullRequestItem] = []
    var look = LinkedLineLook()
    /// The agent header the line sits under, which tells a driver apart the
    /// same issue under two agents.
    var owner: String? = nil

    var body: some View {
        LinkedLine(look: look, chips: requests.isEmpty ? nil : SidebarRequestChips(requests: requests, issue: identifier)) {
            if let issue = state?.issue {
                LinearIssueGlyph(issue, changeKey: identifier)
            } else {
                Image(systemName: "circle.dotted").emphasis(.subtle)
            }
        } content: {
            if let issue = state?.issue {
                LinkedLineTitle(title: issue.title, key: identifier, emphasis: look.isCurrent ? .primary : .secondary)
            }
            Text(identifier)
                .animation(AgentGroupBar.fade) { $0.emphasis(look.referenceEmphasis(hasTitle: state?.issue != nil)) }
                .lineLimit(1)
                .fixedSize()
            if state?.issue == nil, let word = TaskRowDetails.linearStatusWord(state) {
                Text(word)
                    .emphasis(.subtle)
                    .lineLimit(1)
            }
            if case .stale(_, let reason) = state {
                Image(systemName: "exclamationmark.circle")
                    .emphasis(.secondary)
                    .help(reason)
            }
        }
        .help(look.help(help))
        .plumeID(
            AccessibilityID.taskLinearIssueLine,
            label: owner.map { "\(identifier) · \($0)" } ?? identifier,
            value: controlValue
        )
    }

    /// Names the issue in full, whose title may be truncated.
    private var help: String {
        state?.issue.map { "\(identifier) \($0.title)\n\($0.stateName)" } ?? identifier
    }

    private var controlValue: String? {
        let values = look.controlValues + (owner.map { ["agent: \($0)"] } ?? [])
        return values.isEmpty ? nil : values.joined(separator: "; ")
    }
}
