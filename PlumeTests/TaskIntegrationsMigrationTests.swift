import Testing
import Foundation
import SwiftData
@testable import Plume

/// A store written before tabs held links opens with the current schema
/// without being moved aside, and the migration moves each task's links and
/// pins onto its first top-level agent tab, once. Its unlinks go onto the
/// other agent tabs as suppressed, so a tab that never named the issue shows
/// nothing. `Fixtures/TaskIntegrationsStore/README.md` describes the fixture.
@MainActor
struct TaskIntegrationsMigrationTests {
    private let taskA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000000")!
    private let taskB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000000")!
    private let taskC = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000000")!
    private let taskD = UUID(uuidString: "DDDDDDDD-0000-0000-0000-000000000000")!
    private let pins = [
        PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 10),
        PullRequestReference(owner: "ryanmoelter", repo: "plume", number: 11),
    ]

    private func openFixture() throws -> (ModelContainer, URL) {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/TaskIntegrationsStore/Plume.store")
        let folder = FileManager.default.temporaryDirectory.appending(path: "TaskIntegrationsMigration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = folder.appending(path: "Plume.store")
        try FileManager.default.copyItem(at: fixture, to: store)
        return (PlumeApp.makeModelContainer(at: store), folder)
    }

    private func tasks(in context: ModelContext) throws -> [UUID: WorkTask] {
        Dictionary(uniqueKeysWithValues: try context.fetch(FetchDescriptor<WorkTask>()).map { ($0.id, $0) })
    }

    private func tab(_ suffix: String, of task: WorkTask) throws -> TaskTab {
        try #require(task.tabs.first { $0.id.uuidString.hasSuffix(suffix) })
    }

    @Test func theOldStoreOpensWithoutBeingMovedAside() throws {
        let (container, folder) = try openFixture()
        defer { try? FileManager.default.removeItem(at: folder) }

        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!files.contains { $0.hasSuffix(".bak") })
        #expect(try Set(tasks(in: container.mainContext).values.map(\.title)) == ["A", "B", "C", "D"])
    }

    @Test func linksMoveToTheFirstTopLevelAgentTab() throws {
        let (container, folder) = try openFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = container.mainContext

        try TaskIntegrationsMigration.run(in: context)

        let tasks = try tasks(in: context)
        let a = try #require(tasks[taskA])
        let target = try tab("000000000003", of: a)
        let moved = TaskIntegrations.decode(target.integrationsData)
        #expect(a.integrationsData == nil)
        #expect(moved.linear == LinearTaskLinks(
            manual: [LinearIssueRef(identifier: "PLUME-1")],
            promoted: [LinearIssueRef(identifier: "PLUME-2")],
            agentStarted: [LinearIssueRef(identifier: "PLUME-3")],
            unlinked: ["PLUME-4"]
        ))
        #expect(moved.pullRequests?.pinned == pins)
        #expect(try tab("000000000002", of: a).integrationsData == nil)
        for suffix in ["000000000001", "000000000004"] {
            let other = TaskIntegrations.decode(try tab(suffix, of: a).integrationsData)
            #expect(other.linear == LinearTaskLinks(suppressed: ["PLUME-4"]))
            #expect(other.pullRequests == nil)
        }

        let b = try #require(tasks[taskB])
        #expect(b.isArchived)
        #expect(b.integrationsData == nil)
        #expect(TaskIntegrations.decode(try tab("000000000001", of: b).integrationsData).linear?.manual
            == [LinearIssueRef(identifier: "PLUME-5")])

        let c = try #require(tasks[taskC])
        #expect(TaskIntegrations.decode(c.integrationsData).pullRequests?.pinned == pins)
        #expect(try tab("000000000001", of: c).integrationsData == nil)

        let d = try #require(tasks[taskD])
        #expect(d.integrationsData == nil)
        #expect(try tab("000000000001", of: d).integrationsData == nil)
    }

    @Test func aSecondRunChangesNothing() throws {
        let (container, folder) = try openFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = container.mainContext

        try TaskIntegrationsMigration.run(in: context)
        func snapshot() throws -> [Data?] {
            try tasks(in: context).values.sorted { $0.id.uuidString < $1.id.uuidString }.flatMap { task in
                [task.integrationsData] + task.orderedTabs.map(\.integrationsData)
            }
        }
        let before = try snapshot()
        try TaskIntegrationsMigration.run(in: context)

        #expect(!context.hasChanges)
        #expect(try snapshot() == before)
    }

    @Test func mergingKeepsTheTabsLinksFirst() {
        let tab = TaskIntegrations(
            linear: LinearTaskLinks(manual: [LinearIssueRef(identifier: "X-2")], unlinked: ["X-9"]),
            pullRequests: PullRequestTaskLinks(pinned: [pins[1]])
        )
        let task = TaskIntegrations(
            linear: LinearTaskLinks(manual: [LinearIssueRef(identifier: "X-1"), LinearIssueRef(identifier: "X-2")], unlinked: ["X-8"]),
            pullRequests: PullRequestTaskLinks(pinned: pins)
        )

        let merged = TaskIntegrationsMigration.merge(task, into: tab)

        #expect(merged.linear?.manual.map(\.identifier) == ["X-2", "X-1"])
        #expect(merged.linear?.unlinked == ["X-9", "X-8"])
        #expect(merged.pullRequests?.pinned == [pins[1], pins[0]])
    }
}
