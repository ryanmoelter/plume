import Testing
import Foundation
import SwiftData
@testable import Plume

/// Writes `Fixtures/TaskIntegrationsStore/` with the schema from before tabs
/// held integrations. Runs only when `PLUME_WRITE_OLD_STORE_FIXTURE` is set.
@MainActor
struct OldStoreFixtureGenerator {
    @Test func writeOldStoreFixture() throws {
        guard ProcessInfo.processInfo.environment["PLUME_WRITE_OLD_STORE_FIXTURE"] != nil else { return }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/TaskIntegrationsStore", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Plume.store")

        let schema = Schema([TaskGroup.self, WorkTask.self, TaskTab.self])
        let configuration = ModelConfiguration(schema: schema, url: url)
        do {
            let container = try ModelContainer(for: schema, configurations: [configuration])
            let context = ModelContext(container)

            let full = LinearTaskLinks(
                manual: [LinearIssueRef(identifier: "PLUME-1")],
                promoted: [LinearIssueRef(identifier: "PLUME-2")],
                agentStarted: [LinearIssueRef(identifier: "PLUME-3")],
                unlinked: ["PLUME-4"]
            )
            let pins = PullRequestTaskLinks(pinned: [
                PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 10),
                PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 11),
            ])

            let taskA = makeTask("A", id: "AAAAAAAA-0000-0000-0000-000000000000", order: 0, in: context)
            taskA.integrationsData = TaskIntegrations(linear: full, pullRequests: pins).encoded()
            let parent = makeTab(.agent, id: "AAAAAAAA-0000-0000-0000-000000000003", order: 2, task: taskA, in: context)
            let child = makeTab(.agent, id: "AAAAAAAA-0000-0000-0000-000000000001", order: 0, task: taskA, in: context)
            child.parentTabIDRaw = parent.id.uuidString
            makeTab(.terminal, id: "AAAAAAAA-0000-0000-0000-000000000002", order: 1, task: taskA, in: context)
            makeTab(.agent, id: "AAAAAAAA-0000-0000-0000-000000000004", order: 3, task: taskA, in: context)

            let taskB = makeTask("B", id: "BBBBBBBB-0000-0000-0000-000000000000", order: 1, in: context)
            taskB.isArchived = true
            taskB.archivedAt = Date(timeIntervalSince1970: 1_800_000_000)
            taskB.integrationsData = TaskIntegrations(
                linear: LinearTaskLinks(manual: [LinearIssueRef(identifier: "PLUME-5")]), pullRequests: pins
            ).encoded()
            makeTab(.agent, id: "BBBBBBBB-0000-0000-0000-000000000001", order: 0, task: taskB, in: context)

            let taskC = makeTask("C", id: "CCCCCCCC-0000-0000-0000-000000000000", order: 2, in: context)
            taskC.integrationsData = TaskIntegrations(pullRequests: pins).encoded()
            makeTab(.terminal, id: "CCCCCCCC-0000-0000-0000-000000000001", order: 0, task: taskC, in: context)

            let taskD = makeTask("D", id: "DDDDDDDD-0000-0000-0000-000000000000", order: 3, in: context)
            makeTab(.agent, id: "DDDDDDDD-0000-0000-0000-000000000001", order: 0, task: taskD, in: context)

            try context.save()
        }
        // Folds the WAL into the store so the fixture is one file.
        let checkpoint = Process()
        checkpoint.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        checkpoint.arguments = [url.path, "PRAGMA journal_mode=DELETE;"]
        try checkpoint.run()
        checkpoint.waitUntilExit()
        #expect(checkpoint.terminationStatus == 0)
    }

    private func makeTask(_ title: String, id: String, order: Int, in context: ModelContext) -> WorkTask {
        let task = WorkTask(title: title, orderIndex: order)
        task.id = UUID(uuidString: id)!
        context.insert(task)
        return task
    }

    @discardableResult
    private func makeTab(_ kind: TabKind, id: String, order: Int, task: WorkTask, in context: ModelContext) -> TaskTab {
        let tab = TaskTab(kind: kind, orderIndex: order, task: task)
        tab.id = UUID(uuidString: id)!
        context.insert(tab)
        task.tabs.append(tab)
        return tab
    }
}
