import Foundation
import Testing
@testable import Plume

/// A store that won't open moves aside whole, since a fresh store that finds
/// the old one's write-ahead log is corrupted by it.
@MainActor
struct ArchivedStoreTests {
    private func contents(of directory: URL) throws -> [String: String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return try Dictionary(uniqueKeysWithValues: names.map {
            ($0, try String(contentsOf: directory.appending(path: $0), encoding: .utf8))
        })
    }

    private func archive(_ files: [String]) throws -> [String: String] {
        let directory = FileManager.default.temporaryDirectory.appending(path: "archived-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in files { try Data(name.utf8).write(to: directory.appending(path: name)) }
        PlumeApp.archiveStore(directory.appending(path: "Plume.store"))
        return try contents(of: directory)
    }

    @Test func theLogAndSharedMemoryMoveWithTheStore() throws {
        let files = ["Plume.store", "Plume.store-shm", "Plume.store-wal"]
        let moved = try archive(files + ["other"])
        #expect(moved.count == 4)
        #expect(moved["other"] == "other")
        for file in files {
            let copy = moved.first { $0.key.hasPrefix(file + ".") }
            #expect(copy?.key.hasSuffix(".bak") == true, "\(file)")
            #expect(copy?.value == file)
        }
        let suffixes = files.compactMap { file in moved.keys.first { $0.hasPrefix(file + ".") }?.dropFirst(file.count) }
        #expect(Set(suffixes).count == 1)
    }

    @Test func aStoreWithNoLogStillMoves() throws {
        let moved = try archive(["Plume.store"])
        #expect(moved.count == 1)
        #expect(moved.keys.first?.hasSuffix(".bak") == true)
    }
}
