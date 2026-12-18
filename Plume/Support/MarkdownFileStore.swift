import Foundation
import Observation

/// Watches one markdown file on disk and republishes its content live, for
/// the plan panel. Mirrors `TranscriptStore`'s shape but keyed by
/// nothing — a single file at a time is all any one viewer needs.
@MainActor
@Observable
final class MarkdownFileStore {
    private(set) var content: String?

    private var watcher: FileWatcher?
    private var path: String?
    private var pending: Task<Void, Never>?
    /// Bumped by every read and by `stop`, so a read that finishes after a
    /// newer one, or after the store moved on, publishes nothing.
    private var readGeneration = 0

    private let debounce: Duration

    /// Fires after every published read. Tests await this instead of polling a
    /// clock, which a parallel run's CPU-bound suites can outlast.
    var didRead: (() -> Void)?

    init(debounce: Duration = .milliseconds(250)) {
        self.debounce = debounce
    }

    func watch(path: String) {
        guard self.path != path else {
            read()
            return
        }

        stop()
        self.path = path
        read()

        let watcher = FileWatcher(url: URL(fileURLWithPath: path)) { [weak self] in
            self?.scheduleRead()
        }
        watcher.start()
        self.watcher = watcher
    }

    func stop() {
        watcher?.stop()
        watcher = nil
        pending?.cancel()
        pending = nil
        path = nil
        readGeneration += 1
        content = nil
    }

    private func scheduleRead() {
        pending?.cancel()
        pending = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            read()
        }
    }

    /// Off the main actor: a chat mounting starts a watch, and a task
    /// switch must not wait on the disk.
    private func read() {
        guard let path else { return }
        readGeneration += 1
        let generation = readGeneration
        Task { [weak self] in
            let content = await Task.detached(priority: .userInitiated) {
                try? String(contentsOfFile: path, encoding: .utf8)
            }.value
            guard let self, self.readGeneration == generation else { return }
            self.content = content
            self.didRead?()
        }
    }
}
