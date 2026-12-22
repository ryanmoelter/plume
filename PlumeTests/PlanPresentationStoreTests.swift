import Foundation
import Testing

@testable import Plume

@MainActor
struct PlanPresentationStoreTests {
    @Test func unknownTabIsClosed() {
        #expect(PlanPresentationStore().presentation(for: UUID()) == .hidden(.closed))
    }

    @Test func statePersistsPerTab() {
        let store = PlanPresentationStore()
        let a = UUID(), b = UUID()
        store.set(.expanded, for: a)
        store.set(.hidden(.dockBar), for: b)
        #expect(store.presentation(for: a) == .expanded)
        #expect(store.presentation(for: b) == .hidden(.dockBar))
    }

    @Test func forgetReturnsToClosed() {
        let store = PlanPresentationStore()
        let a = UUID()
        store.set(.expanded, for: a)
        store.forget(tabID: a)
        #expect(store.presentation(for: a) == .hidden(.closed))
    }
}
