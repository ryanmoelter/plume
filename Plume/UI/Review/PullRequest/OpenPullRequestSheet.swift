import Observation
import SwiftData
import SwiftUI

/// Which task the Open Pull Request sheet is showing for, if any.
@MainActor
@Observable
final class OpenPullRequestPrompt {
    static let shared = OpenPullRequestPrompt()
    var taskID: UUID?
}

/// Asks for `owner/repo#123` or a pull request URL, and opens its review tab.
struct OpenPullRequestSheet: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openTaskTab) private var openTaskTab
    let task: WorkTask

    @State private var text = ""

    private var reference: PullRequestReference? {
        PullRequestReference(parsing: text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Open Pull Request")
                .font(.headline)
            TextField("owner/repo#123 or a pull request URL", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 360)
                .onSubmit(open)
                .plumeID(AccessibilityID.openPRField, value: text, setValue: { text = $0 })
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Open", action: open)
                    .keyboardShortcut(.defaultAction)
                    .plumeID(AccessibilityID.openPRConfirm, invoke: open)
                    .disabled(reference == nil)
            }
        }
        .padding(Spacing.l)
    }

    private func open() {
        guard let reference else { return }
        if task.isReviewsSurface {
            let root = ReviewQueueStore.shared.root(for: reference)
            let opened = ReviewQueueOpening.open(reference, root: root, in: context)
            if opened.task.id != task.id { openTaskTab?(opened.task.id, opened.tab.id) }
        } else {
            ReviewNavigation.openPullRequest(reference, in: task, context: context)
        }
        dismiss()
    }
}
