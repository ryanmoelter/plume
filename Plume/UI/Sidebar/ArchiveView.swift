import SwiftData
import SwiftUI

/// Lists archived tasks and lets the user bring them back or delete them for
/// good. `MainWindow`'s query filters `isArchived` tasks out, so this is the
/// only way to see them again.
struct ArchiveView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @Query(filter: #Predicate<WorkTask> { $0.isArchived })
    private var archivedTasks: [WorkTask]

    /// Most recently archived first. `archivedAt` is nil for tasks archived
    /// before this field existed, which fall to the bottom rather than
    /// scrambling in among dated ones.
    private var sortedTasks: [WorkTask] {
        archivedTasks.sorted { lhs, rhs in
            switch (lhs.archivedAt, rhs.archivedAt) {
            case let (l?, r?): l > r
            case (nil, nil): lhs.orderIndex < rhs.orderIndex
            case (nil, _): false
            case (_, nil): true
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // `List` already virtualizes rows via NSTableView; rows here are
            // uniform and cheap, so there's no case for a LazyVStack, which
            // carries its own scroll-hang risk (docs/chat-list.md).
            List(sortedTasks) { task in
                HStack(spacing: Spacing.s) {
                    VStack(alignment: .leading, spacing: Spacing.xxxs) {
                        Text(TitleStore.shared.displayTitle(for: task))
                            .lineLimit(2)
                            .truncationMode(.tail)
                        if let path = task.storedTabDirectory {
                            Text(path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        // Nil for a task archived before this field existed;
                        // omitted rather than shown as a wrong or empty date.
                        if let archivedAt = task.archivedAt {
                            Text(archivedAt.formatted(.relative(presentation: .named)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button {
                        TaskStore.unarchive(task)
                    } label: {
                        Image(systemName: "tray.and.arrow.up")
                    }
                    .buttonStyle(.borderless)
                    .help("Unarchive")
                    .plumeID(AccessibilityID.archivedTaskUnarchiveButton)
                    Button(role: .destructive) {
                        TaskStore.delete(task, in: context)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete")
                }
                .padding(.vertical, Spacing.xxs)
            }
            .overlay {
                if sortedTasks.isEmpty {
                    ContentUnavailableView(
                        "No Archived Tasks",
                        systemImage: "archivebox",
                        description: Text("Tasks you archive from the sidebar show up here.")
                    )
                }
            }

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Spacing.s)
        }
        .frame(width: 420, height: 360)
        .navigationTitle("Archive")
    }
}
