import CoreGraphics
import Foundation
import SwiftUI

/// The pane that narrows while a split opens, as its content sees one frame.
struct SplitOpeningStep: Equatable {
    /// The width it had before the split, and the width it settles at.
    let startWidth: CGFloat
    let finalWidth: CGFloat
    /// From 0 to 1.
    let progress: CGFloat
}

extension EnvironmentValues {
    /// Nil unless this view's pane is narrowing into a split.
    @Entry var splitOpeningStep: SplitOpeningStep?
}

/// Animates a task going from one pane to two.
///
/// The pane holding the tab that was on screen narrows into place. The other
/// slides in from its edge at its final width, so it lays out only once.
@MainActor
@Observable
final class SplitOpening {
    nonisolated struct Panes: Equatable {
        var taskID: UUID
        /// The tab each pane shows, from the left.
        var shown: [UUID]
    }

    nonisolated struct Frame: Equatable {
        var narrowingPane: Int
        var progress: CGFloat
    }

    let spring = SnapSpring()
    private var last: Panes?
    private var narrowingPane: Int?
    /// Holds the first frame until the new pane's content has mounted.
    private var isWaitingToStart = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let deadline: Duration

    /// `deadline` ends an opening whose clock never ticks, as in a window
    /// that isn't drawn, which would otherwise hold its first frame.
    init(deadline: Duration = .seconds(SwitchTransitionStyle.slowFactor)) {
        self.deadline = deadline
    }

    /// What to draw for `panes`. Safe in `body`: the frame that first has two
    /// panes reads them against the last one, before `update` has run.
    func frame(for panes: Panes, reduceMotion: Bool) -> Frame? {
        guard !reduceMotion else { return nil }
        if let pane = Self.narrowingPane(from: last, to: panes) {
            return Frame(narrowingPane: pane, progress: 0)
        }
        guard last?.taskID == panes.taskID, panes.shown.count == 2, let narrowingPane else { return nil }
        if isWaitingToStart { return Frame(narrowingPane: narrowingPane, progress: 0) }
        return spring.isMoving ? Frame(narrowingPane: narrowingPane, progress: spring.value) : nil
    }

    func update(_ panes: Panes, reduceMotion: Bool) {
        let opening = reduceMotion ? nil : Self.narrowingPane(from: last, to: panes)
        let endsOpening = panes.taskID != last?.taskID || panes.shown.count != 2
        last = panes
        if let opening {
            narrowingPane = opening
            isWaitingToStart = true
            generation &+= 1
            let started = generation
            AfterCommit.perform { [weak self] in
                guard let self, generation == started, isWaitingToStart else { return }
                isWaitingToStart = false
                let motion = Spring(duration: SplitSnapping.snapIn.duration * SwitchTransitionStyle.slowFactor, bounce: 0)
                // A few points short is close enough: each step of the tail
                // relays out the chat to move less than that.
                spring.start(from: 0, velocity: 0, to: 1, with: motion, tolerance: 0.01)
                end(generation: started, after: deadline)
            }
        } else if endsOpening {
            stop()
        }
    }

    func stop() {
        narrowingPane = nil
        isWaitingToStart = false
        spring.stop()
    }

    private func end(generation started: Int, after delay: Duration) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, generation == started else { return }
            stop()
        }
    }

    /// A terminal or a VM's screen redraws at every width it takes, so it
    /// takes only the last.
    nonisolated static func takesFinalWidthAtOnce(kind: TabKind, transport: AgentTransport) -> Bool {
        kind == .terminal || kind == .vm || (kind == .agent && transport == .terminal)
    }

    /// The pane that keeps the tab `old` showed alone, when `new` splits it.
    nonisolated static func narrowingPane(from old: Panes?, to new: Panes) -> Int? {
        guard let old, old.taskID == new.taskID, old.shown.count == 1, new.shown.count == 2 else { return nil }
        return new.shown.firstIndex(of: old.shown[0]) ?? 0
    }
}
