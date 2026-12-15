import Foundation
import os
import SwiftData

/// Moves an older build's task-level links and pins onto the task's primary
/// agent tab (`TaskStore.primaryAgentTab`), merging with whatever that tab
/// already holds, and clears the task's field. The unlinked list goes onto
/// every live agent tab, children included, as a task-level unlink demoted
/// the issue for all of them. A task with no such tab keeps its data, so a
/// second run changes nothing.
enum TaskIntegrationsMigration {
    static func run(in context: ModelContext) throws {
        let tasks = try context.fetch(FetchDescriptor<WorkTask>()).filter { $0.integrationsData != nil }
        var changed = false
        for task in tasks {
            guard let tab = TaskStore.primaryAgentTab(of: task) else {
                Log.app.debug("Task \(task.id, privacy: .public) has links but no agent tab to move them to")
                continue
            }
            let source = TaskIntegrations.decode(task.integrationsData)
            let merged = merge(source, into: TaskIntegrations.decode(tab.integrationsData))
            tab.integrationsData = merged.isEmpty ? nil : merged.encoded()
            if let unlinked = source.linear?.unlinked, !unlinked.isEmpty {
                for other in task.orderedLiveTabs where other.kind == .agent && other.id != tab.id {
                    var integrations = TaskIntegrations.decode(other.integrationsData)
                    var links = integrations.linear ?? LinearTaskLinks()
                    links.unlinked = union(links.unlinked, unlinked)
                    integrations.linear = links
                    other.integrationsData = integrations.encoded()
                }
            }
            task.integrationsData = nil
            changed = true
        }
        if changed { try context.save() }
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
