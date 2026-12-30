import Foundation

/// Whether this process hosts PlumeTests, which must never start the
/// developer's own `claude`, `codex` or `agy`.
nonisolated enum TestHost {
    static let isRunning = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || NSClassFromString("XCTestCase") != nil
}
