import Foundation
import Testing
@testable import Plume

/// A tab's secret proves that tab and no other, and tells a subagent from the
/// agent whose tab ID it shares.
struct CLITabSecretTests {
    private let tab = UUID()

    @Test func aSecretProvesOnlyItsOwnTab() {
        let secret = CLITabSecret.secret(for: tab, holder: .tab)
        #expect(CLITabSecret.holder(of: secret, for: tab) == .tab)
        #expect(CLITabSecret.holder(of: secret, for: UUID()) == nil)
    }

    @Test(arguments: [nil, "", "not base64!", Data(count: 32).base64EncodedString()])
    func anythingElseProvesNothing(_ secret: String?) {
        #expect(CLITabSecret.holder(of: secret, for: tab) == nil)
    }

    @Test func aTabsEnvironmentCarriesItsSecretAndTheSharedOneDoesNot() {
        func environment(isSubagent: Bool) -> [String: String] {
            LoginShellCommand.plumeEnvironment(taskID: nil, tabID: tab, socketPath: nil, bundleID: nil, isSubagent: isSubagent)
        }
        #expect(CLITabSecret.holder(of: environment(isSubagent: false)["PLUME_TAB_SECRET"], for: tab) == .tab)
        #expect(CLITabSecret.holder(of: environment(isSubagent: true)["PLUME_TAB_SECRET"], for: tab) == .subagent)
        #expect(LoginShellCommand.sharedPlumeEnvironment(socketPath: nil, bundleID: nil)["PLUME_TAB_SECRET"] == nil)
        #expect(LoginShellCommand.instanceKeys.contains("PLUME_TAB_SECRET"))
    }
}
