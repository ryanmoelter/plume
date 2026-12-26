import Foundation
import Testing

@testable import Plume

/// Covers what Plume keeps about a foldable between streams.
struct SimulatorFoldMemoryTests {
    private let udid = "6C1D7F0E-0000-4000-8000-000000000001"
    private let boot = Date(timeIntervalSince1970: 1)

    @Test func theLastScreenOutlivesAStreamButNotABoot() {
        let folds = SimulatorFoldMemory()
        #expect(folds.isFolded(udid: udid, boot: boot) == nil)
        folds.record(false, udid: udid, boot: boot)
        #expect(folds.isFolded(udid: udid.lowercased(), boot: boot) == false)
        #expect(folds.isFolded(udid: udid, boot: boot + 1) == nil)
        #expect(folds.isFolded(udid: udid, boot: nil) == nil)
    }
}
