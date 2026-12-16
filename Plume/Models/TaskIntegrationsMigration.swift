import Foundation
import os
import SwiftData

/// Moves an older build's task-level links and pins onto the task's primary
/// agent tab (`TaskStore.primaryAgentTab`), merging with whatever that tab
/// already holds, and clears the task's field. No other tab is written. A
/// task with no agent tab keeps its data until it gains one, so a second run
/// changes nothing.
enum TaskIntegrationsMigration {
    static func run(in context: ModelContext) throws {
        let tasks = try context.fetch(FetchDescriptor<WorkTask>())
        var changed = false
        for task in tasks where migrate(task) {
            changed = true
        }
        if changed { try context.save() }
    }

    /// Returns whether the task's data moved.
    @discardableResult
    static func migrate(_ task: WorkTask) -> Bool {
        guard task.integrationsData != nil else { return false }
        guard let tab = TaskStore.primaryAgentTab(of: task) else {
            Log.app.debug("Task \(task.id, privacy: .public) has links but no agent tab to move them to")
            return false
        }
        let source = TaskIntegrations.decode(task.integrationsData)
        let merged = merge(source, into: TaskIntegrations.decode(tab.integrationsData))
        tab.integrationsData = merged.isEmpty ? nil : merged.encoded()
        task.integrationsData = nil
        return true
    }

    static func merge(_ source: TaskIntegrations, into target: TaskIntegrations) -> TaskIntegrations {
        var result = target
        if let linear = source.linear {
            var links = target.linear ?? LinearTaskLinks()
            links.manual = union(links.manual, linear.manual)
            links.promoted = union(links.promoted, linear.promoted)
            links.agentStarted = union(links.agentStarted, linear.agentStarted)
            links.unlinked = union(links.unlinked, linear.unlinked)
            result.linear = links.isEmpty ? nil : links
        }
        if let pins = source.pullRequests {
            let pinned = union(target.pullRequests?.pinned ?? [], pins.pinned)
            result.pullRequests = pinned.isEmpty ? nil : PullRequestTaskLinks(pinned: pinned)
        }
        return result
    }

    private static func union<Element: Equatable>(_ first: [Element], _ second: [Element]) -> [Element] {
        first + second.filter { !first.contains($0) }
    }
}
