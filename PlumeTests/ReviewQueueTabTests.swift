import Foundation
import SwiftData
import Testing
@testable import Plume

struct ReviewQueueRoutingTests {
    private let github = URL(string: "https://github.com/o/r/pull/1")!

    @Test func aFixtureRowOpensInPlumeOnlyWithTheLabOn() {
        #expect(ReviewQueueRouting.choice(for: github, rowsAreFixtures: true, labEnabled: true, destination: .github) == .plume)
        #expect(ReviewQueueRouting.choice(for: github, rowsAreFixtures: true, labEnabled: false, destination: .plume) == .nowhere)
    }

    @Test func aRealRowFollowsItsDestination() {
        #expect(ReviewQueueRouting.choice(for: github, rowsAreFixtures: false, labEnabled: true, destination: .plume) == .plume)
        #expect(ReviewQueueRouting.choice(for: github, rowsAreFixtures: false, labEnabled: true, destination: .github) == .browser(github))
        #expect(
            ReviewQueueRouting.choice(for: github, rowsAreFixtures: false, labEnabled: true, destination: .linearDiffs)
                == .browser(URL(string: "https://linear.review/o/r/pull/1")!)
        )
    }

    @Test func aRealRowWithTheLabOffOpensTheBrowser() {
        #expect(ReviewQueueRouting.choice(for: github, rowsAreFixtures: false, labEnabled: false, destination: .plume) == .browser(github))
    }
}

@MainActor
struct ReviewQueueTabTests {
    @Test func theKindPersistsAsItsRawValue() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.addTab(to: task, kind: .reviewQueue, in: context)
        try context.save()

        let id = tab.id
        let fetched = try #require(
            try ModelContext(container).fetch(FetchDescriptor<TaskTab>(predicate: #Predicate { $0.id == id })).first
        )
        #expect(fetched.kindRaw == "reviewQueue")
        #expect(fetched.kind == .reviewQueue)
        #expect(fetched.providerID == nil)
        #expect(fetched.displayTitle == "Reviews")
    }
}
