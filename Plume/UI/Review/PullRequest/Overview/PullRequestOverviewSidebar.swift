import AppKit
import SwiftUI

/// Reviewers, assignees, labels, checks and details, each a titled section.
struct PullRequestOverviewSidebar: View {
    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing
    /// Lays the sections out in two columns, for a narrow tab.
    var isCompact = false
    var onShowFiles: () -> Void = {}

    private static let compactColumns = [
        GridItem(.flexible(), spacing: Spacing.l, alignment: .topLeading),
        GridItem(.flexible(), alignment: .topLeading),
    ]

    var body: some View {
        if isCompact {
            LazyVGrid(columns: Self.compactColumns, alignment: .leading, spacing: Spacing.base) { sections }
        } else {
            VStack(alignment: .leading, spacing: Spacing.base) { sections }
        }
    }

    @ViewBuilder
    private var sections: some View {
        ReviewersSection(detail: detail, reviewing: reviewing)
        AssigneesSection(detail: detail, reviewing: reviewing)
        LabelsSection(detail: detail, reviewing: reviewing)
        ChecksSection(detail: detail)
        DetailsSection(detail: detail, onShowFiles: onShowFiles)
    }
}

private struct SidebarSection<Content: View>: View, ThemedView {
    @Environment(\.theme) var theme

    let title: String
    var editID: String?
    var canEdit = false
    var isWorking = false
    var edit: () -> Void = {}
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xxs) {
                Text(title)
                    .font(typography.caption.semibold)
                    .emphasis(.secondary)
                Spacer(minLength: 0)
                if isWorking { ProgressView().controlSize(.mini) }
                if canEdit, let editID {
                    Button(action: edit) {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .emphasis(.subtle)
                    .help("Edit \(title.lowercased())")
                    .plumeID(editID, invoke: edit)
                    .disabled(isWorking)
                }
            }
            content()
            Divider().padding(.top, Spacing.xxs)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct EmptyLine: View, ThemedView {
    @Environment(\.theme) var theme
    let text: String

    var body: some View {
        Text(text)
            .font(typography.caption.font)
            .emphasis(.subtle)
    }
}

private struct ReviewersSection: View, ThemedView {
    @Environment(\.theme) var theme
    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing

    @State private var isEditing = false

    /// Only requested users: re-requesting someone who already reviewed
    /// would ask them again.
    private var requestedUsers: [PullRequestDetail.Actor] {
        detail.reviewers.compactMap { reviewer in
            guard reviewer.status == .requested, case .user(let actor) = reviewer.identity else { return nil }
            return actor
        }
    }

    var body: some View {
        SidebarSection(
            title: "Reviewers",
            editID: AccessibilityID.prReviewersEdit,
            canEdit: detail.viewer.canEditReviewers,
            edit: { isEditing = true }
        ) {
            if detail.reviewers.isEmpty {
                EmptyLine(text: "No reviews requested")
            }
            ForEach(detail.reviewers) { reviewer in
                HStack(spacing: Spacing.xs) {
                    switch reviewer.identity {
                    case .user(let actor): AvatarView(actor: actor, size: 18)
                    case .team: Image(systemName: "person.2.fill").frame(width: 18).emphasis(.subtle)
                    }
                    Text(reviewer.displayName)
                        .font(typography.caption.font)
                        .lineLimit(1)
                        .emphasis(.primary)
                    Spacer(minLength: 0)
                    PullRequestGlyphImage(glyph: ReviewStatePresentation.glyph(reviewer.status))
                        .font(typography.caption.font)
                }
                .plumeID(AccessibilityID.prReviewerRow, label: reviewer.displayName, value: ReviewStatePresentation.glyph(reviewer.status).label)
            }
        }
        .popover(isPresented: $isEditing, arrowEdge: .leading) {
            PullRequestPeoplePicker(
                title: "Request reviews",
                reviewing: reviewing,
                current: requestedUsers
            ) { logins in
                try await reviewing.setReviewers(logins: logins)
            }
        }
    }
}

private struct AssigneesSection: View, ThemedView {
    @Environment(\.theme) var theme
    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing

    @State private var isEditing = false

    var body: some View {
        SidebarSection(
            title: "Assignees",
            editID: AccessibilityID.prAssigneesEdit,
            canEdit: detail.viewer.canEditAssignees,
            edit: { isEditing = true }
        ) {
            if detail.assignees.isEmpty {
                EmptyLine(text: "No one")
            }
            ForEach(detail.assignees) { actor in
                HStack(spacing: Spacing.xs) {
                    AvatarView(actor: actor, size: 18)
                    Text(actor.login)
                        .font(typography.caption.font)
                        .lineLimit(1)
                        .emphasis(.primary)
                }
                .plumeID(AccessibilityID.prAssigneeRow, label: actor.login)
            }
        }
        .popover(isPresented: $isEditing, arrowEdge: .leading) {
            PullRequestPeoplePicker(
                title: "Assign people",
                reviewing: reviewing,
                current: detail.assignees
            ) { logins in
                try await reviewing.setAssignees(logins: logins)
            }
        }
    }
}

private struct LabelsSection: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.pullRequestFailureReporter) private var reporter

    let detail: PullRequestDetail
    let reviewing: any PullRequestReviewing

    @State private var isEditing = false
    @State private var selection: [PullRequestDetail.Label] = []
    @State private var isApplying = false

    var body: some View {
        SidebarSection(
            title: "Labels",
            editID: AccessibilityID.prLabelsEdit,
            canEdit: detail.viewer.canEditLabels,
            isWorking: isApplying,
            edit: beginEditing
        ) {
            if detail.labels.isEmpty {
                EmptyLine(text: "None yet")
            } else {
                FlowLayout(spacing: Spacing.xxs, lineSpacing: Spacing.xxs) {
                    ForEach(detail.labels) { LabelPill(label: $0) }
                }
            }
        }
        .popover(isPresented: $isEditing, arrowEdge: .leading) {
            PullRequestLabelPicker(reviewing: reviewing, selection: $selection, isPresented: $isEditing)
        }
        .onChange(of: isEditing) { _, isOpen in
            if !isOpen { applyIfChanged() }
        }
    }

    private func beginEditing() {
        selection = detail.labels
        isEditing = true
    }

    private func applyIfChanged() {
        let labels = selection
        guard Set(labels.map(\.id)) != Set(detail.labels.map(\.id)) else { return }
        performPullRequestWrite(isWorking: $isApplying, reporter: reporter) {
            try await reviewing.setLabels(labels)
        }
    }
}

private struct ChecksSection: View, ThemedView {
    @Environment(\.theme) var theme

    let detail: PullRequestDetail

    @State private var showsList = false

    var body: some View {
        let summary = ChecksSummary(detail.checks)
        let toggle = { showsList.toggle() }
        SidebarSection(title: "Checks") {
            Button(action: toggle) {
                PullRequestChecksSummaryLine(summary: summary)
                    .font(typography.caption.font)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Show every check")
            .plumeID(AccessibilityID.prChecksSummary, label: "sidebar", value: summary.countText, invoke: toggle)
            .disabled(summary.total == 0)
            .popover(isPresented: $showsList, arrowEdge: .leading) {
                ScrollView {
                    PullRequestChecksList(checks: detail.checks)
                        .padding(.horizontal, Spacing.xxs)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Spacing.s)
                .frame(width: 320)
            }
        }
    }
}

private struct DetailsSection: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    let detail: PullRequestDetail
    let onShowFiles: () -> Void

    var body: some View {
        SidebarSection(title: "Details") {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.xxs) {
                    branch(detail.headRefName)
                    Image(systemName: "arrow.right").emphasis(.subtle)
                    branch(detail.baseRefName)
                }
                Button(action: onShowFiles) {
                    HStack(spacing: Spacing.xs) {
                        Text("+\(detail.additions)").foregroundStyle(ChatRole.success(for: colorScheme))
                        Text("−\(detail.deletions)").foregroundStyle(ChatRole.danger(for: colorScheme))
                        Text("\(detail.changedFiles) \(detail.changedFiles == 1 ? "file" : "files")").emphasis(.secondary)
                    }
                    .font(typography.caption.mono)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Show Files")
                .plumeID(AccessibilityID.prShowFiles, invoke: onShowFiles)
                fact("Opened", detail.createdAt)
                fact("Updated", detail.updatedAt)
            }
            .font(typography.caption.font)
        }
    }

    private func branch(_ name: String) -> some View {
        let copy = {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(name, forType: .string)
        }
        return Button(action: copy) {
            Text(name)
                .font(typography.caption.mono)
                .lineLimit(1)
                .truncationMode(.middle)
                .emphasis(.primary)
        }
        .buttonStyle(.borderless)
        .help("Copy \(name)")
        .plumeID(AccessibilityID.prCopyBranch, label: name, invoke: copy)
    }

    private func fact(_ title: String, _ date: Date) -> some View {
        HStack(spacing: Spacing.xxs) {
            Text(title).emphasis(.subtle)
            RelativeTimeText(date: date).emphasis(.secondary)
        }
    }
}
