import Foundation
import os

/// The Home composer's last destination, saved so a draft restored after a
/// relaunch keeps the project it was written for. Read off the main thread at
/// init, and rewritten off it after a short delay, like `DraftStore`. A store
/// made with no file keeps the destination in memory.
@MainActor
final class HomeDestinationStore {
    /// The test host has no bundle ID, so `AppPaths` falls back to the
    /// installed app's directory; tests keep the destination in memory instead.
    static let shared = HomeDestinationStore(file: NSClassFromString("XCTestCase") == nil ? defaultFile : nil)

    static var defaultFile: URL {
        AppPaths.applicationSupport.appending(path: "home-destination.json")
    }

    private let file: URL?
    private let writeDelay: Duration
    /// Serial, so the read queued at init lands before any write.
    private let disk = DispatchQueue(label: "HomeDestinationStore", qos: .utility)
    private let loading: Task<HomeDestination?, Never>?
    private var saved: HomeDestination?
    private var pendingWrite: Task<Void, Never>?

    init(file: URL? = nil, writeDelay: Duration = .milliseconds(500)) {
        self.file = file
        self.writeDelay = writeDelay
        guard let file else {
            loading = nil
            return
        }
        loading = Task { [disk] in
            await withCheckedContinuation { continuation in
                disk.async { continuation.resume(returning: Self.load(from: file)) }
            }
        }
    }

    /// What the file held at launch.
    func restored() async -> HomeDestination? {
        await loading?.value
    }

    func save(_ destination: HomeDestination) {
        guard destination != saved else { return }
        saved = destination
        guard file != nil, pendingWrite == nil else { return }
        pendingWrite = Task { [weak self, writeDelay] in
            do { try await Task.sleep(for: writeDelay) } catch { return }
            await self?.write()
        }
    }

    private func write() async {
        pendingWrite = nil
        guard let file, let saved else { return }
        await withCheckedContinuation { continuation in
            disk.async {
                Self.persist(saved, to: file)
                continuation.resume()
            }
        }
    }

    /// Waits for the pending write, if any, and everything queued before it.
    func waitForWrites() async {
        await pendingWrite?.value
        await withCheckedContinuation { continuation in disk.async { continuation.resume() } }
    }

    /// Writes any pending change now, blocking until it is on disk. For
    /// termination, when a delayed write would never run.
    func flush() {
        guard let file, let pending = pendingWrite else { return }
        pending.cancel()
        pendingWrite = nil
        guard let saved else { return }
        disk.sync { Self.persist(saved, to: file) }
    }

    /// An unreadable file restores nothing; the next save replaces it.
    nonisolated static func load(from file: URL) -> HomeDestination? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        do {
            return try JSONDecoder().decode(HomeDestination.self, from: data)
        } catch {
            Log.app.error("Could not read the saved Home destination: \(error, privacy: .public)")
            return nil
        }
    }

    private nonisolated static func persist(_ destination: HomeDestination, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(destination).write(to: file, options: .atomic)
        } catch {
            Log.app.error("Could not write the Home destination: \(error, privacy: .public)")
        }
    }
}
