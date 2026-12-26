import Foundation
import Testing

@testable import Plume

struct ACPCommandTests {
    @Test(arguments: [
        "300K",
        "300k",
        "0.5M",
        "1.25m",
        "80%",
        "100%",
        "0.5%",
        "700000",
        "4294967295",
        " 300K \n",
    ])
    func acceptsValidAutoCompactOverrides(raw: String) {
        #expect(ACPCommand.validatedAutoCompactOverride(raw) == raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @Test(arguments: [
        "100.0%",
        "00100.000%",
        "000700000",
        "0.001K",
        "0.000001M",
        "4294967.295K",
        "4294967.2959K",
        "4294.9672959M",
        "0.0000000000000000000001%",
    ])
    func acceptsExactBoundaryAutoCompactOverrides(raw: String) {
        #expect(ACPCommand.validatedAutoCompactOverride(raw) == raw)
    }

    @Test(arguments: [
        "",
        "   ",
        "0",
        "0K",
        "0M",
        "0%",
        "0.0%",
        "0.0009K",
        "0.0000009M",
        ".5M",
        ".5K",
        ".5%",
        "300.K",
        "1.M",
        "80.%",
        "-300K",
        "+300K",
        "100.1%",
        "100.00000001%",
        "101%",
        "300KB",
        "300KiB",
        "abc",
        ".",
        ".K",
        ".%",
        "4294967296",
        "4294967.296K",
        "4294.967296M",
        "5000M",
        String(repeating: "9", count: 100),
        String(repeating: "9", count: 100) + "M",
        "1..2K",
        "80 %",
        "300 K",
        "1.5",
        "1e5",
        "NaN%",
    ])
    func rejectsInvalidAutoCompactOverrides(raw: String) {
        #expect(ACPCommand.validatedAutoCompactOverride(raw) == nil)
    }

    @Test func environmentInjectsValidatedAutoCompactOverrideOnlyWhenValid() {
        let taskID = UUID()
        let tabID = UUID()

        let withValid = ACPCommand.environment(
            taskID: taskID,
            tabID: tabID,
            socketPath: "/tmp/plume.sock",
            bundleID: "com.plume.test",
            autoCompactOverride: " 300K \n"
        )
        #expect(withValid[ACPCommand.autoCompactOverrideEnvironmentKey] == "300K")

        for candidate: String? in [nil, "", "   ", "0", "100.1%", "300KB", "4294967296"] {
            let env = ACPCommand.environment(
                taskID: taskID,
                tabID: tabID,
                socketPath: "/tmp/plume.sock",
                bundleID: "com.plume.test",
                autoCompactOverride: candidate
            )
            #expect(env[ACPCommand.autoCompactOverrideEnvironmentKey] == nil)
        }
    }

    @Test func argumentsPrefixEnvOverrideOnlyWhenValid() {
        #expect(ACPCommand.arguments() == ["agy", "acp"])
        #expect(ACPCommand.arguments(autoCompactOverride: " 300K ") == ["env", "AGY_CLI_AUTO_COMPACT_OVERRIDE=300K", "agy", "acp"])
        #expect(ACPCommand.arguments(autoCompactOverride: "") == ["agy", "acp"])
        #expect(ACPCommand.arguments(autoCompactOverride: ".5M") == ["agy", "acp"])
    }

    @Test func argumentsAppendRepeatableAddDirFlagsForNonEmptyDirectories() {
        #expect(ACPCommand.arguments(additionalDirectories: []) == ["agy", "acp"])
        #expect(ACPCommand.arguments(additionalDirectories: ["", "   "]) == ["agy", "acp"])
        #expect(ACPCommand.arguments(additionalDirectories: ["/a"]) == ["agy", "acp", "--add-dir", "/a"])
        #expect(
            ACPCommand.arguments(additionalDirectories: ["/a", "", "/b c", "/it's here"])
                == ["agy", "acp", "--add-dir", "/a", "--add-dir", "/b c", "--add-dir", "/it's here"]
        )
        #expect(
            ACPCommand.arguments(autoCompactOverride: "300K", additionalDirectories: ["/a", "/b c"])
                == ["env", "AGY_CLI_AUTO_COMPACT_OVERRIDE=300K", "agy", "acp", "--add-dir", "/a", "--add-dir", "/b c"]
        )
    }
}
