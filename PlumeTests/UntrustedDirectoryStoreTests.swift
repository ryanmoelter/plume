import Foundation
import Testing
@testable import Plume

/// The message a refused launch carried survives later refusals that carry
/// none, such as the resume a follow-up message triggers, so trusting the
/// folder can still send it.
@MainActor
struct UntrustedDirectoryStoreTests {
    @Test func aRefusalWithoutAMessageKeepsTheEarlierOne() {
        let store = UntrustedDirectoryStore()
        let tabID = UUID()
        let opening: [UserContentBlock] = [.text("first")]

        store.markUntrusted(tabID: tabID, path: "/tmp/x", message: opening)
        store.markUntrusted(tabID: tabID, path: "/tmp/x", message: [])
        store.markUntrusted(tabID: tabID, path: "/tmp/x")

        #expect(store.refusedMessage(forTab: tabID) == opening)
    }

    @Test func clearingDropsTheRefusedMessage() {
        let store = UntrustedDirectoryStore()
        let tabID = UUID()
        store.markUntrusted(tabID: tabID, path: "/tmp/x", message: [.text("first")])

        store.clear(tabID: tabID)

        #expect(store.refusedMessage(forTab: tabID) == nil)
        #expect(store.path(forTab: tabID) == nil)
    }
}
