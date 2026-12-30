import Foundation
import Testing
@testable import Plume

/// The test host uses a shell without startup files and a PATH that resolves
/// no executables. The probe can still find shell builtins and absolute paths.
///
/// Every test here drives the one process-wide cache. On the main actor, no
/// other suite can clear it partway through a test.
@MainActor
@Suite(.serialized)
struct ClaudeCLILocatorTests {
    @Test func aNameNoShellCanResolveReadsUnavailable() {
        ClaudeCLILocator.invalidate()
        defer { ClaudeCLILocator.invalidate() }

        #expect(!ClaudeCLILocator.isAvailable(commandName: "plume-definitely-not-a-command-x9f2"))
    }

    @Test func aShellBuiltinReadsAvailable() {
        ClaudeCLILocator.invalidate()
        defer { ClaudeCLILocator.invalidate() }

        #expect(ClaudeCLILocator.isAvailable(commandName: "cd"))
    }

    /// Each provider must have its own cached availability result.
    @Test func differentCommandsHaveIndependentCacheEntries() {
        ClaudeCLILocator.invalidate()
        defer { ClaudeCLILocator.invalidate() }

        #expect(ClaudeCLILocator.isAvailable(commandName: "cd"))
        #expect(!ClaudeCLILocator.isAvailable(commandName: "plume-definitely-not-a-command-x9f2"))
        #expect(ClaudeCLILocator.isAvailable(commandName: "cd"))
    }

    @Test func anAnswerIsKeptUntilInvalidated() throws {
        let command = FileManager.default.temporaryDirectory.appending(path: "plume-cli-\(UUID().uuidString)")
        ClaudeCLILocator.invalidate()
        defer {
            ClaudeCLILocator.invalidate()
            try? FileManager.default.removeItem(at: command)
        }

        #expect(!ClaudeCLILocator.isAvailable(commandName: command.path))
        try Data("#!/bin/sh\n".utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        #expect(!ClaudeCLILocator.isAvailable(commandName: command.path))

        ClaudeCLILocator.invalidate()
        #expect(ClaudeCLILocator.isAvailable(commandName: command.path))
    }
}
