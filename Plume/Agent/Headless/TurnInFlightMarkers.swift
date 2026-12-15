import Foundation

/// One file per tab whose headless Claude turn is running, named by the tab's
/// id and holding the turn's start in epoch seconds. A quit or crash leaves
/// it behind, which is how a relaunch finds a turn it cut off.
///
/// Writes, removals and reads share one serial queue, so they land in the
/// order they were asked for and never on the main thread.
nonisolated struct TurnInFlightMarkers: Sendable {
    static let shared = TurnInFlightMarkers(directory: AppPaths.turnsInFlightDirectory)

    let directory: URL

    private static let queue = DispatchQueue(label: "com.ryanmoelter.Plume.turns-in-flight")

    /// Nil removes the tab's marker.
    func record(_ since: Date?, tabID: UUID) {
        let file = file(for: tabID)
        let directory = directory
        Self.queue.async {
            let manager = FileManager.default
            guard let since else {
                try? manager.removeItem(at: file)
                return
            }
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? Data(String(since.timeIntervalSince1970).utf8).write(to: file, options: .atomic)
        }
    }

    func start(tabID: UUID) async -> Date? {
        let file = file(for: tabID)
        return await withCheckedContinuation { continuation in
            Self.queue.async {
                let seconds = (try? String(contentsOf: file, encoding: .utf8)).flatMap { Double($0) }
                continuation.resume(returning: seconds.map(Date.init(timeIntervalSince1970:)))
            }
        }
    }

    private func file(for tabID: UUID) -> URL {
        directory.appending(path: tabID.uuidString)
    }
}
