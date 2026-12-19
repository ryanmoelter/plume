import Foundation
import SwiftData
import Testing
@testable import Plume

struct ReviewQueueRoutingTests {
    @Test func theOpenMarkShowsWhereTheRowOpens() {
        let url = URL(string: "https://github.com/o/r/pull/1")!
        #expect(ReviewQueueRouting.openSymbol(for: .plume) == "chevron.forward")
        #expect(ReviewQueueRouting.openSymbol(for: .browser(url)) == LinkOpenIcon.symbol)
        #expect(ReviewQueueRouting.openSymbol(for: .nowhere) == LinkOpenIcon.symbol)
    }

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

struct OwnerPrefixModeTests {
    @Test func autoHidesOwnersWhileEveryNameIsUnique() {
        #expect(!OwnerPrefixMode.auto.showsOwner(amongNamesWithOwner: ["a/app", "b/web", "a/cli"]))
    }

    @Test func autoShowsOwnersWhenTwoOwnersShareAName() {
        #expect(OwnerPrefixMode.auto.showsOwner(amongNamesWithOwner: ["a/app", "b/app", "a/web"]))
    }

    @Test func autoComparesNamesIgnoringCase() {
        #expect(OwnerPrefixMode.auto.showsOwner(amongNamesWithOwner: ["a/App", "b/app"]))
        #expect(!OwnerPrefixMode.auto.showsOwner(amongNamesWithOwner: ["Org/app", "org/app"]))
    }

    @Test func alwaysAndNeverIgnoreTheNames() {
        #expect(OwnerPrefixMode.always.showsOwner(amongNamesWithOwner: ["a/app"]))
        #expect(!OwnerPrefixMode.never.showsOwner(amongNamesWithOwner: ["a/app", "b/app"]))
    }

    @Test func aConfigurationWithoutTheSettingDecodesAsAuto() throws {
        let configuration = try JSONDecoder().decode(
            ProjectsConfiguration.self, from: Data(#"{"defaults":{},"repositories":{}}"#.utf8)
        )
        #expect(configuration.reviewQueueOwnerPrefix == nil)
    }
}
