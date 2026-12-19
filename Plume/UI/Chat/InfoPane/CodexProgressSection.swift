import SwiftUI

struct CodexProgressSection: View {
    let progress: CodexTurnProgress
    @State private var isExpanded = true

    var body: some View {
        InfoPaneBracketedSection(isExpanded: isExpanded) {
            InfoPaneSectionHeader(
                title: "Progress", icon: .symbol("checklist"), isExpanded: isExpanded,
                accessibilityID: AccessibilityID.infoPaneProgressToggle
            ) {
                withAnimation(InfoPaneLayout.sectionAnimation) { isExpanded.toggle() }
            } accessory: {
                Text(progress.count).monospacedDigit()
            }
        } rows: {
            if isExpanded {
                ForEach(progress.steps.indices, id: \.self) { index in
                    let step = progress.steps[index]
                    HStack(alignment: .firstTextBaseline, spacing: InfoPaneLayout.columnSpacing) {
                        InfoPaneIcon { Image(systemName: symbol(for: step.status)) }
                        Text(step.text)
                    }
                    .emphasis(step.status == .inProgress ? .primary : .secondary)
                    .padding(.vertical, InfoPaneLayout.rowVerticalPadding)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(step.text)
                    .accessibilityValue(step.status.label)
                    .plumeID(AccessibilityID.infoPaneProgressStep, label: step.text, value: step.status.label)
                }
            }
        }
    }

    private func symbol(for status: CodexTurnProgress.Status) -> String {
        switch status {
        case .pending: "circle"
        case .inProgress: "circle.inset.filled"
        case .completed: "checkmark.circle"
        }
    }
}
