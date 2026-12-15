import Testing
@testable import Plume

struct RemoteControlBulkTargetTests {
    @Test(arguments: [
        ([true, true, false], false),
        ([true, false], true),
        ([false, false], true),
        ([true, true], false),
        ([true, false, false], true),
        ([], true),
    ] as [([Bool], Bool)])
    func majorityTarget(states: [Bool], expected: Bool) {
        #expect(RemoteControlBulkTarget.majorityTarget(for: states) == expected)
    }

    @Test func negatedFlipsState() {
        #expect(RemoteControlBulkTarget.negated(true) == false)
        #expect(RemoteControlBulkTarget.negated(false) == true)
    }
}
