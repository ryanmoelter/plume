import SwiftUI

/// The mention menu above the composer: Linear issues, pull requests and
/// files, already matched and ranked by `MentionAutocompleteController`.
struct MentionAutocompleteView: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let candidates: [MentionCandidate]
    let selectedIndex: Int
    let isLoading: Bool
    let onSelect: (Int) -> Void
    var isTopOfPanel = true
    var isBottomOfPanel = false

    var body: some View {
        ComposerSuggestionPanel(
            items: candidates,
            selectedIndex: selectedIndex,
            onSelect: onSelect,
            isTopOfPanel: isTopOfPanel,
            isBottomOfPanel: isBottomOfPanel,
            status: isLoading ? "Searching" : nil,
            row: row
        )
        .announcesSelection(candidates.indices.contains(selectedIndex) ? Self.label(for: candidates[selectedIndex]) : nil)
        .plumeID(AccessibilityID.composerMentionMenu)
    }

    private func row(_ index: Int, _ candidate: MentionCandidate) -> some View {
        HStack(spacing: Spacing.xs) {
            switch candidate {
            case .filter(let filter):
                Text(filter.token)
                    .font(typography.caption.monoMedium)
                    .emphasis(.secondary)
                Text(filter.summary)
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                    .lineLimit(1)
            case .linear(let issue):
                LinearIssueGlyph(stateType: issue.stateType, progress: issue.startedProgress, colorHex: issue.stateColor)
                    .imageScale(.small)
                Text(issue.identifier)
                    .font(typography.caption.monoMedium)
                title(issue.title)
            case .pullRequest(let pull), .mergeRequest(let pull):
                Image(systemName: Self.symbol(for: pull))
                    .imageScale(.small)
                    .foregroundStyle(Self.tint(for: pull, colorScheme: colorScheme))
                Text(verbatim: Self.label(for: candidate))
                    .font(typography.caption.monoMedium)
                title(pull.title)
            case .file(let entry):
                Image(systemName: entry.isDirectory ? "folder" : "doc")
                    .imageScale(.small)
                    .emphasis(.secondary)
                Text(entry.isDirectory ? entry.name + "/" : entry.name)
                    .font(typography.caption.monoMedium)
                    .lineLimit(1)
                if !entry.folder.isEmpty {
                    Text(entry.folder)
                        .font(typography.caption.font)
                        .emphasis(.subtle)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
        }
        .plumeID(
            AccessibilityID.composerMentionRow,
            label: Self.label(for: candidate),
            value: index == selectedIndex ? "selected" : nil,
            invoke: { onSelect(index) }
        )
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(typography.caption.font)
            .emphasis(.secondary)
            .lineLimit(1)
    }

    static func label(for candidate: MentionCandidate) -> String {
        switch candidate {
        case .linear(let issue): issue.identifier
        case .mergeRequest(let pull): "!\(pull.number)"
        case .pullRequest(let pull): "#\(pull.number)"
        case .file(let entry): entry.path
        case .filter(let filter): filter.rawValue + ":"
        }
    }

    static func symbol(for pull: MentionCandidate.PullRequestEntry) -> String {
        switch pull.state {
        case .merged: "arrow.trianglehead.pull"
        case .closed: "nosign"
        case .open: pull.isDraft ? "circle.dashed" : "arrow.trianglehead.pull"
        }
    }

    static func tint(for pull: MentionCandidate.PullRequestEntry, colorScheme: ColorScheme) -> AnyShapeStyle {
        switch pull.state {
        case .merged: AnyShapeStyle(ChatRole.merged(for: colorScheme))
        case .closed: AnyShapeStyle(ChatRole.danger(for: colorScheme))
        case .open: pull.isDraft ? AnyShapeStyle(.secondary) : AnyShapeStyle(ChatRole.success(for: colorScheme))
        }
    }
}
