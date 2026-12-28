import Foundation
import Testing

@testable import Plume

/// The output overlay's store waits for the task's file to appear, then
/// follows what the task writes to it.
@MainActor
struct BackgroundTaskOutputStoreTests {
    @Test(.hangGuard) func followsAFileThatAppearsLaterAndGrows() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "output-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let absent = directory.appending(path: "absent.output")
        let output = directory.appending(path: "task.output")
        let store = BackgroundTaskOutputStore(candidates: [absent.path, output.path])
        #expect(store.state == .loading)

        store.start()
        defer { store.stop() }
        await waitForObservedCondition { store.state == .missing }
        #expect(store.path == nil)

        try Data("one\n".utf8).write(to: output)
        await waitForObservedCondition { text(of: store) != nil }
        #expect(text(of: store)?.text == "one\n")
        #expect(text(of: store)?.lineCount == 1)
        #expect(store.path == output.path)

        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("two\n".utf8))
        await waitForObservedCondition { text(of: store)?.text == "one\ntwo\n" }
        #expect(text(of: store)?.lineCount == 2)
        // A view that shows the first revision appends to it.
        #expect(text(of: store)?.edit != nil)
    }

    private func text(of store: BackgroundTaskOutputStore) -> BackgroundTaskOutputStore.Output? {
        guard case .text(let output) = store.state else { return nil }
        return output
    }
}
