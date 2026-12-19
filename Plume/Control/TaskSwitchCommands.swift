#if DEBUG
import AppKit
import SwiftData

extension InProcessControlBackend {
    func tasks() throws -> TaskListResult {
        guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
        let selected = window.selectedTaskID()
        let describe = { (task: WorkTask) -> TaskDescription in
            let tab = self.focusedTab(of: task)
            return TaskDescription(
                id: task.id.uuidString,
                title: TitleStore.shared.displayTitle(for: task),
                isSelected: task.id == selected,
                tabKind: tab?.kind.rawValue,
                expectsRows: tab.map(self.expectsRows) ?? false,
                tabs: task.orderedLiveTabs.map { tab in
                    TabDescription(
                        id: tab.id.uuidString, title: tab.displayTitle, kind: tab.kind.rawValue, paneIndex: tab.paneIndex
                    )
                }
            )
        }
        return TaskListResult(
            tasks: try windowTasks().map(describe),
            reviewsSurface: TaskStore.existingReviewsSurface(in: window.context).map(describe)
        )
    }

    func selectTask(_ params: SelectTaskParams) async throws -> SwitchLatencyReport {
        guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
        let all = try windowTasks()
        let candidates = all.map { (id: $0.id, title: TitleStore.shared.displayTitle(for: $0)) }
        let targetID = try TaskQuery.match(params.task, in: candidates)
        let fromID = try params.from.map { try TaskQuery.match($0, in: candidates) }
        guard let target = all.first(where: { $0.id == targetID }) else { throw ControlError.notFound(params.task) }
        if fromID == targetID { throw ControlError.badParams("task and from name the same task") }
        if fromID == nil, params.repeatCount > 1 {
            throw ControlError.badParams("repeat needs from, or every round after the first re-selects the target")
        }
        if fromID == nil, window.selectedTaskID() == targetID {
            throw ControlError.badParams("\(params.task) is already selected; pass from")
        }
        let source = fromID.flatMap { id in all.first { $0.id == id } }

        let activity = ControlActivity.begin(reason: "Measuring task switches")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        var samples: [SwitchLatencyMeasurement] = []
        for round in 0..<params.repeatCount {
            // Switching to a task already selected never places rows, so the
            // round would wait out the timeout.
            if let source, round > 0 || window.selectedTaskID() != source.id {
                _ = await measureSwitch(to: source, in: window, timeout: params.timeout)
                try await Task.sleep(for: .seconds(params.settle))
            }
            samples.append(await measureSwitch(to: target, in: window, timeout: params.timeout, via: params.via, holdMs: params.holdMs))
            try await Task.sleep(for: .seconds(params.settle))
        }
        return SwitchLatencyReport(samples: samples)
    }

    private func measureSwitch(
        to task: WorkTask, in window: CLICommandHandler.WindowRegistration, timeout: Double,
        via: SelectTaskParams.Via = .selection, holdMs: Double? = nil
    ) async -> SwitchLatencyMeasurement {
        let tab = focusedTab(of: task)
        let target = tab.flatMap(ContentReadiness.Target.init)
        let title = TitleStore.shared.displayTitle(for: task)
        let awaitReady = {
            if let target {
                ContentReadiness.shared.whenReady([target], timeout: timeout) { outcome in
                    if outcome == .ready { SwitchLatencyProbe.noteReady() }
                }
            }
        }
        if via == .click, let row = ControlRegistry.shared.entries(id: AccessibilityID.taskRow, label: title).first?.entry,
           let hostWindow = row.window {
            // The title line, clear of the nested agent lines.
            let point = WindowGeometry.appKitPoint(
                fromTopLeft: CGPoint(x: row.frame.midX, y: row.frame.minY + min(10, row.frame.height / 2)),
                contentHeight: hostWindow.contentView?.bounds.height ?? 0
            )
            let hold = holdMs.map { Duration.milliseconds($0) } ?? SyntheticClick.releaseDelay
            let measured = await SwitchLatencyProbe.measureClick(
                title, timeout: timeout, tabID: tab?.id, expectsRows: tab.map(expectsRows) ?? false,
                awaitsReady: target != nil, beforeClick: awaitReady
            ) {
                await SyntheticClick.perform(at: point, in: hostWindow, hold: hold)
            }
            if let measured { return measured }
        }
        return await withCheckedContinuation { continuation in
            SwitchLatencyProbe.begin(
                title,
                tabID: tab?.id,
                expectsRows: tab.map(expectsRows) ?? false,
                timeout: timeout,
                awaitsReady: target != nil
            ) { continuation.resume(returning: $0) }
            awaitReady()
            SwitchLatencyProbe.time("reveal") { window.reveal(task.id) }
        }
    }

    func selectedTaskPaneCount() throws -> Int {
        let selected = CLICommandHandler.shared.frontmostWindow?.selectedTaskID()
        return try windowTasks().first { $0.id == selected }?.paneCount ?? 1
    }

    private func windowTasks() throws -> [WorkTask] {
        guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
        let descriptor = FetchDescriptor<WorkTask>(predicate: WorkTask.listedPredicate)
        // The sidebar's order: groups by `orderIndex`, then ungrouped, each
        // section's tasks by `orderIndex`.
        return try window.context.fetch(descriptor).sorted { lhs, rhs in
            let left = lhs.group?.orderIndex ?? .max
            let right = rhs.group?.orderIndex ?? .max
            return left != right ? left < right : lhs.orderIndex < rhs.orderIndex
        }
    }

    private func focusedTab(of task: WorkTask) -> TaskTab? {
        task.orderedTabs.first { $0.id == task.selectedTabID } ?? task.orderedTabs.first
    }

    private func expectsRows(_ tab: TaskTab) -> Bool {
        tab.kind == .agent && (tab.sessionJSONLPath != nil || tab.agentSessionID != nil)
    }
}
#endif
