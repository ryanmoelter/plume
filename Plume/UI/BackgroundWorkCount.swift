import SwiftUI

/// Running background work, monitors counted apart from everything else.
nonisolated struct BackgroundWorkCount: Equatable, Sendable {
    var tasks: Int
    var monitors: Int

    init(tasks: Int, monitors: Int) {
        self.tasks = tasks
        self.monitors = monitors
    }

    init(_ entries: [BackgroundTaskTracker.Entry]) {
        monitors = entries.count { $0.kind == .monitor }
        tasks = entries.count - monitors
    }

    var isEmpty: Bool { tasks == 0 && monitors == 0 }

    /// "1 background task, 2 monitors", leaving out a kind with none.
    var text: String? {
        let parts = [
            tasks > 0 ? Self.taskText(tasks) : nil,
            monitors > 0 ? Self.monitorText(monitors) : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    static func taskText(_ count: Int) -> String {
        count == 1 ? "1 background task" : "\(count) background tasks"
    }

    static func monitorText(_ count: Int) -> String {
        count == 1 ? "1 monitor" : "\(count) monitors"
    }
}

/// A glyph and a count for each kind of background work, leaving out a kind
/// with none.
struct BackgroundWorkCountGlyphs: View {
    let count: BackgroundWorkCount
    var symbol: KeyPath<StatusSymbol, String> = \.name
    var spacing: CGFloat = Spacing.xs
    /// Set where the counts should sit back from their glyphs.
    var countEmphasis: Emphasis?

    var body: some View {
        HStack(spacing: spacing) {
            if count.tasks > 0 {
                item(.backgroundTasks, count.tasks)
                    .help(BackgroundWorkCount.taskText(count.tasks))
                    .transition(.opacity)
            }
            if count.monitors > 0 {
                item(.monitor, count.monitors)
                    .help(BackgroundWorkCount.monitorText(count.monitors))
                    .transition(.opacity)
            }
        }
        .animation(IconTransition<Int, EmptyView>.change, value: count.tasks > 0)
        .animation(IconTransition<Int, EmptyView>.change, value: count.monitors > 0)
    }

    private func item(_ kind: StatusSymbol, _ count: Int) -> some View {
        HStack(spacing: Spacing.xxxs) {
            Image(systemName: kind[keyPath: symbol])
            if let countEmphasis {
                Text("\(count)").emphasis(countEmphasis)
            } else {
                Text("\(count)")
            }
        }
    }
}
