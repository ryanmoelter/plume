import SwiftUI

struct CodexProgressSection: View {
    let progress: CodexTurnProgress
    @State private var isExpanded = true
    @Environment(\.infoPaneIsOpen) private var isPaneOpen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: "Progress", icon: .symbol("checklist"), isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneProgressToggle
            ) {
                withAnimation(reduceMotion ? nil : InfoPaneLayout.sectionAnimation) { isExpanded.toggle() }
            } accessory: {
                Text(progress.count).monospacedDigit()
            }
        } rows: {
            if isExpanded {
                CodexProgressRows(progress: progress, accessibilityID: AccessibilityID.infoPaneProgressStep)
            }
        }
        .preference(key: InfoPaneShowsProgressSteps.self, value: isPaneOpen && isExpanded)
    }
}

struct InfoPaneShowsProgressSteps: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct CodexComposerProgress: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false
    let progress: CodexTurnProgress
    let step: CodexTurnProgress.Step
    let maxHeight: CGFloat

    init?(progress: CodexTurnProgress?, paneShowsSteps: Bool, maxHeight: CGFloat) {
        guard !paneShowsSteps, let progress, let step = progress.sidebarStep else { return nil }
        self.progress = progress
        self.step = step
        self.maxHeight = maxHeight
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: InfoPaneLayout.columnSpacing) {
                    InfoPaneIcon { Image(systemName: isExpanded ? "checklist" : step.status.symbol) }
                    Text(isExpanded ? "Progress" : step.text).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(progress.count).monospacedDigit()
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.vertical, dimensions.panelContentInset)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse progress" : "Expand progress")
            .accessibilityLabel(isExpanded
                ? "Progress, \(progress.count) complete"
                : "Progress, \(step.text), \(progress.count) complete")
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .plumeID(
                AccessibilityID.composerProgressToggle,
                label: isExpanded ? "Progress" : step.text,
                value: "\(isExpanded ? "expanded" : "collapsed") \(progress.count)",
                invoke: toggle
            )
            if isExpanded {
                ScrollView {
                    CodexProgressRows(progress: progress, accessibilityID: AccessibilityID.composerProgressStep)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: maxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
            }
        }
        .font(typography.caption.font)
        .padding(.horizontal, dimensions.composerFieldInset)
        .clipped()
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : InfoPaneLayout.sectionAnimation) { isExpanded.toggle() }
    }
}

private struct CodexProgressRows: View {
    let progress: CodexTurnProgress
    let accessibilityID: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(progress.steps.indices, id: \.self) { index in
                let step = progress.steps[index]
                HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                    InfoPaneIcon { Image(systemName: step.status.symbol) }
                    Text(step.text)
                }
                .emphasis(step.status == .inProgress ? .primary : .secondary)
                .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(step.text)
                .accessibilityValue(step.status.label)
                .plumeID(accessibilityID, label: step.text, value: step.status.label)
            }
        }
    }
}

private extension CodexTurnProgress.Status {
    var symbol: String {
        switch self {
        case .pending: "circle"
        case .inProgress: "ellipsis.circle.fill"
        case .completed: "checkmark.circle"
        case .skipped: "minus.circle"
        case .failed: "xmark.circle"
        }
    }
}
