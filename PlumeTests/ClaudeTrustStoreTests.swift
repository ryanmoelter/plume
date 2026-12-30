import Testing
import Foundation
@testable import Plume

struct ClaudeTrustStoreTests {
    private func writeFixture(_ json: String) -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-\(UUID().uuidString).json").path
        try? json.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    @Test func trustedPathReadsTrue() {
        let path = writeFixture("""
        {"projects": {"/Users/ryan/repo": {"hasTrustDialogAccepted": true}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }

    @Test func untrustedPathReadsFalse() {
        let path = writeFixture("""
        {"projects": {"/Users/ryan/repo": {"hasTrustDialogAccepted": false}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }

    @Test func entryAbsentReadsFalse() {
        let path = writeFixture("""
        {"projects": {"/Users/ryan/other": {"hasTrustDialogAccepted": true}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }

    @Test func missingFileReadsFalse() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID().uuidString).json").path

        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }

    @Test func trustIsInheritedFromAnAncestor() {
        let path = writeFixture("""
        {"projects": {"/Users/ryan/repo": {"hasTrustDialogAccepted": true}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/repo/.plume/worktrees/x", claudeJSONPath: path))
    }

    /// The CLI records nothing for a directory it trusted by inheritance, so
    /// the nearest explicit answer is the only one there is to honor.
    @Test func nearerAncestorOverridesAFartherOne() {
        let path = writeFixture("""
        {"projects": {
          "/Users/ryan": {"hasTrustDialogAccepted": true},
          "/Users/ryan/repo": {"hasTrustDialogAccepted": false}
        }}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo/sub", claudeJSONPath: path))
        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/other", claudeJSONPath: path))
    }

    @Test func anUnrelatedSiblingIsNotTrusted() {
        let path = writeFixture("""
        {"projects": {"/Users/ryan/repo": {"hasTrustDialogAccepted": true}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo-other", claudeJSONPath: path))
    }

    /// Scratch folders under `/private/tmp`, which `/tmp` links to.
    private func withScratch(_ body: (_ spelled: String, _ real: String) throws -> Void) throws {
        let name = "plume-trust-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: "/private/tmp/\(name)", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: "/private/tmp/\(name)") }
        try body("/tmp/\(name)", "/private/tmp/\(name)")
    }

    private func isTrusted(_ folder: String, given projects: [String: Bool]) throws -> Bool {
        let entries = projects.mapValues { ["hasTrustDialogAccepted": $0] }
        let data = try JSONSerialization.data(withJSONObject: ["projects": entries])
        let path = writeFixture(String(decoding: data, as: UTF8.self))
        defer { try? FileManager.default.removeItem(atPath: path) }
        return ClaudeTrustStore.isTrusted(folder, claudeJSONPath: path)
    }

    @Test func aSymlinkInATrustedRepositoryDoesNotTrustWhereItPoints() throws {
        try withScratch { spelled, scratch in
            for folder in ["repo/inside", "elsewhere/sub"] {
                try FileManager.default.createDirectory(atPath: "\(scratch)/\(folder)", withIntermediateDirectories: true)
            }
            try FileManager.default.createSymbolicLink(atPath: "\(scratch)/repo/out", withDestinationPath: "\(scratch)/elsewhere")
            try FileManager.default.createSymbolicLink(atPath: "\(scratch)/repo/in", withDestinationPath: "\(scratch)/repo/inside")
            let repo = ["\(scratch)/repo": true]

            #expect(try !isTrusted("\(scratch)/repo/out", given: repo))
            #expect(try !isTrusted("\(scratch)/repo/out/sub", given: repo))
            #expect(try isTrusted("\(scratch)/repo/in", given: repo))
            #expect(try isTrusted("\(scratch)/repo/out", given: ["\(spelled)/repo/out": true]))
            #expect(try isTrusted("\(scratch)/repo/out/sub", given: ["\(scratch)/elsewhere": true]))
            #expect(try !isTrusted("\(scratch)/repo/in", given: ["\(scratch)/repo": true, "\(scratch)/repo/inside": false]))
        }
    }

    @Test func aFolderReachedThroughASymlinkedAncestorIsTrustedUnderEitherSpelling() throws {
        try withScratch { spelled, real in
            try FileManager.default.createDirectory(atPath: "\(real)/sub", withIntermediateDirectories: true)
            for folder in [spelled, "\(spelled)/sub", "\(spelled)/not-made-yet"] {
                #expect(try isTrusted(folder, given: [spelled: true]))
                #expect(try isTrusted(folder, given: [real: true]))
            }
            #expect(try isTrusted("\(spelled)/sub", given: ["/tmp": true]))
            // `claude -p` records a refusal under the resolved path unasked.
            #expect(try isTrusted(spelled, given: [spelled: true, real: false]))
        }
    }

    @Test func selfAndAncestorsRunsNearestFirstAndEndsAtRoot() {
        #expect(ClaudeTrustStore.selfAndAncestors(of: "/a/b/c") == ["/a/b/c", "/a/b", "/a", "/"])
    }

    private func json(at path: String) -> [String: Any]? {
        FileManager.default.contents(atPath: path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    @Test func grantingTrustKeepsUnrelatedKeys() throws {
        let path = writeFixture("""
        {"numStartups": 42, "oauthAccount": {"email": "a@b.c"}, "tips": [1, 2.5, "x/y"],
         "projects": {"/Users/ryan/other": {"hasTrustDialogAccepted": true, "allowedTools": ["Bash"]}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)

        let root = try #require(json(at: path))
        #expect(root["numStartups"] as? Int == 42)
        #expect((root["oauthAccount"] as? [String: Any])?["email"] as? String == "a@b.c")
        #expect(root["tips"] as? NSArray == [1, 2.5, "x/y"] as NSArray)
        let other = try #require((root["projects"] as? [String: Any])?["/Users/ryan/other"] as? [String: Any])
        #expect(other["allowedTools"] as? [String] == ["Bash"])
        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/other", claudeJSONPath: path))
    }

    @Test func grantingTrustCreatesTheProjectsEntry() throws {
        let path = writeFixture(#"{"numStartups": 1}"#)
        defer { try? FileManager.default.removeItem(atPath: path) }

        try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)

        let projects = try #require(json(at: path)?["projects"] as? [String: Any])
        #expect(projects.keys.sorted() == ["/Users/ryan/repo"])
        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }

    @Test func grantingTrustMergesIntoAnExistingEntry() throws {
        let path = writeFixture("""
        {"projects": {"/Users/ryan/repo": {"hasTrustDialogAccepted": false, "lastCost": 1.5, "mcpServers": {}}}}
        """)
        defer { try? FileManager.default.removeItem(atPath: path) }

        try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)

        let entry = try #require((json(at: path)?["projects"] as? [String: Any])?["/Users/ryan/repo"] as? [String: Any])
        #expect(entry["hasTrustDialogAccepted"] as? Bool == true)
        #expect(entry["lastCost"] as? Double == 1.5)
        #expect(entry["mcpServers"] is [String: Any])
    }

    @Test func grantingTrustLeavesAncestorsAlone() throws {
        let path = writeFixture("{}")
        defer { try? FileManager.default.removeItem(atPath: path) }

        try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo/sub", claudeJSONPath: path)

        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/repo/sub", claudeJSONPath: path))
        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }

    @Test func grantingTrustLeavesAMalformedFileUntouched() throws {
        let path = writeFixture("{not valid json")
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(throws: ClaudeTrustStore.GrantError.malformed) {
            try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)
        }
        #expect(FileManager.default.contents(atPath: path) == Data("{not valid json".utf8))
    }

    @Test func grantingTrustRefusesAProjectsValueThatIsNotAnObject() throws {
        let original = #"{"projects": ["/Users/ryan/repo"]}"#
        let path = writeFixture(original)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(throws: ClaudeTrustStore.GrantError.malformed) {
            try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)
        }
        #expect(FileManager.default.contents(atPath: path) == Data(original.utf8))
    }

    @Test func grantingTrustKeepsTheFilePermissions() throws {
        let path = writeFixture("{}")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)

        try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)

        let permissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func grantingTrustWritesThroughASymlink() throws {
        let target = writeFixture("{}")
        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-link-\(UUID().uuidString).json").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(atPath: target)
        }

        try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: link)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == target)
        #expect(ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: target))
    }

    @Test func grantingTrustToAMissingFileFails() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID().uuidString).json").path

        #expect(throws: ClaudeTrustStore.GrantError.unreadable) {
            try ClaudeTrustStore.grantTrust(to: "/Users/ryan/repo", claudeJSONPath: path)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    /// The temporary directory lives under `/var`, a symlink to `/private/var`:
    /// Plume looks the folder up by the first spelling and the CLI by the second.
    @Test func grantingTrustRecordsTheResolvedPathToo() throws {
        let path = writeFixture("{}")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.removeItem(at: folder)
        }
        let spelled = folder.standardizedFileURL.path
        let resolved = "/private" + spelled
        try #require(spelled.hasPrefix("/var/"))

        try ClaudeTrustStore.grantTrust(to: spelled, claudeJSONPath: path)

        let projects = try #require(json(at: path)?["projects"] as? [String: Any])
        #expect(Set(projects.keys) == [spelled, resolved])
        #expect(ClaudeTrustStore.isTrusted(spelled, claudeJSONPath: path))
        #expect(ClaudeTrustStore.isTrusted(resolved, claudeJSONPath: path))
    }

    @Test(arguments: ["/", "/Users", "/Users/ryan", "/Users/ryan/", "/tmp", "/private/tmp", "/Applications", "/Volumes"])
    func broadFoldersAreTooBroadToGrant(_ folder: String) {
        #expect(ClaudeTrustStore.isTooBroadToGrant(folder, home: "/Users/ryan"))
    }

    @Test(arguments: ["/Users/ryan/repo", "/tmp/project", "/Volumes/Disk/project"])
    func projectFoldersCanBeGranted(_ folder: String) {
        #expect(!ClaudeTrustStore.isTooBroadToGrant(folder, home: "/Users/ryan"))
    }

    @Test func grantingTrustToTheHomeFolderFailsWithoutWriting() throws {
        let original = "{}"
        let path = writeFixture(original)
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(throws: ClaudeTrustStore.GrantError.tooBroad) {
            try ClaudeTrustStore.grantTrust(to: "/Users/ryan", claudeJSONPath: path, home: "/Users/ryan")
        }
        #expect(FileManager.default.contents(atPath: path) == Data(original.utf8))
    }

    @Test func malformedJSONReadsFalse() {
        let path = writeFixture("{not valid json")
        defer { try? FileManager.default.removeItem(atPath: path) }

        #expect(!ClaudeTrustStore.isTrusted("/Users/ryan/repo", claudeJSONPath: path))
    }
}
