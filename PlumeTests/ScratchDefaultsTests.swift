import Foundation
import Testing

@testable import Plume

struct ScratchDefaultsTests {
    @Test func removingASuiteDeletesItsValuesAndItsPlist() throws {
        let suite = "com.ryanmoelter.Plume.tests.scratch-\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        defaults.set("value", forKey: "key")
        defaults.synchronize()
        #expect(FileManager.default.fileExists(atPath: ScratchDefaults.plistURL(for: suite).path))

        ScratchDefaults.remove(suite)

        #expect(UserDefaults(suiteName: suite)?.object(forKey: "key") == nil)
        #expect(!FileManager.default.fileExists(atPath: ScratchDefaults.plistURL(for: suite).path))
        ScratchDefaults.remove(suite)
    }
}
