import Foundation
import os

/// The checkpoint files behind terminal history: one sanitized text file per
/// tab, and the replay copies a restoring shell prints and deletes.
///
/// Every write and delete runs on one serial queue, so a write queued before
/// a delete can never recreate the file. `docs/terminal-history-spec.md` is
/// the reference.
nonisolated final class TerminalHistoryDisk: @unchecked Sendable {
    static let maxAge: TimeInterval = 30 * 24 * 60 * 60

    let directory: URL
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.terminal-history", qos: .utility)
    /// Confined to `queue`.
    private var writtenHashes: [UUID: Int] = [:]

    init(directory: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    var replayDirectory: URL {
        directory.appending(path: "replay", directoryHint: .isDirectory)
    }

    func file(for tabID: UUID) -> URL {
        directory.appending(path: "\(tabID.uuidString).txt")
    }

    /// Trims `screen` off the main thread and rewrites the checkpoint only
    /// when the result changed. Nothing visible left deletes it.
    func write(screen: String, tabID: UUID) {
        queue.async { [self] in
            guard let text = TerminalHistoryTrimmer.prepare(screen) else {
                removeCheckpoint(tabID)
                return
            }
            let hash = text.hashValue
            guard writtenHashes[tabID] != hash else { return }
            do {
                try createPrivateDirectory(directory)
                let url = file(for: tabID)
                try Data(text.utf8).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                writtenHashes[tabID] = hash
            } catch {
                Log.ghostty.error("Could not write terminal history for tab \(tabID, privacy: .public): \(error, privacy: .public)")
            }
        }
    }

    func delete(tabID: UUID) {
        queue.async { [self] in removeCheckpoint(tabID) }
    }

    func deleteAll() {
        queue.async { [self] in
            writtenHashes.removeAll()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Copies the checkpoint for a shell to print and delete, so the
    /// checkpoint itself survives a crash right after launch. The copy ends
    /// with a dim line dated by the checkpoint's capture.
    ///
    /// Runs on the queue, after every capture, delete and sweep queued before
    /// it, so a tab never replays a checkpoint that is about to change.
    func makeReplayCopy(tabID: UUID) async -> URL? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: copyForReplay(tabID: tabID)) }
        }
    }

    private func copyForReplay(tabID: UUID) -> URL? {
        let source = file(for: tabID)
        guard let data = try? Data(contentsOf: source), !data.isEmpty,
              let captured = (try? FileManager.default.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date
        else { return nil }
        let copy = replayDirectory.appending(path: "\(tabID.uuidString)-\(UUID().uuidString).txt")
        do {
            try createPrivateDirectory(directory)
            try createPrivateDirectory(replayDirectory)
            guard FileManager.default.createFile(
                atPath: copy.path,
                contents: data + Data(Self.replayFooter(capturedAt: captured).utf8),
                attributes: [.posixPermissions: 0o600]
            ) else { return nil }
            return copy
        } catch {
            Log.ghostty.error("Could not prepare terminal history for tab \(tabID, privacy: .public): \(error, privacy: .public)")
            return nil
        }
    }

    static func replayFooter(capturedAt date: Date) -> String {
        let marker = "Restored · \(date.formatted(date: .abbreviated, time: .shortened))"
        return TerminalHistorySanitizer.reset + TerminalHistorySanitizer.hyperlinkClose
            + "\u{1B}[2m\(marker)\(TerminalHistorySanitizer.reset)\n"
    }

    /// Empties `replay/`, then deletes checkpoints older than `maxAge` and,
    /// when `keeping` is known, those of tabs no longer in it.
    func sweep(keeping tabIDs: Set<UUID>?) {
        queue.async { [self] in
            try? FileManager.default.removeItem(at: replayDirectory)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            let cutoff = now().addingTimeInterval(-Self.maxAge)
            for url in files where url.pathExtension == "txt" {
                let tabID = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let isOrphan = tabIDs.map { ids in tabID.map { !ids.contains($0) } ?? true } ?? false
                if isOrphan || (modified ?? .distantPast) < cutoff {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// Waits for every write and delete queued so far. False on timeout.
    @discardableResult
    func waitForWrites(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    private func removeCheckpoint(_ tabID: UUID) {
        writtenHashes.removeValue(forKey: tabID)
        try? FileManager.default.removeItem(at: file(for: tabID))
    }

    private func createPrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

/// When terminal tabs capture their output, and which ones do.
///
/// Reads run on the main actor, since the surface lives there; trimming and
/// writing run on `TerminalHistoryDisk`'s queue.
@MainActor
final class TerminalHistoryStore {
    /// Inert in the test host, whose `AppPaths` falls back to the installed
    /// app's directory.
    static let shared = TerminalHistoryStore(
        disk: NSClassFromString("XCTestCase") == nil
            ? TerminalHistoryDisk(directory: AppPaths.terminalHistoryDirectory)
            : nil
    )

    static let captureInterval: Duration = .seconds(60)
    static let sessionsPerPass = 3
    static let passBudget: Duration = .milliseconds(50)
    static let slowReadBackoff: Duration = .seconds(600)
    static let terminationBudget: Duration = .milliseconds(300)
    static let terminationWriteTimeout: TimeInterval = 1

    private let disk: TerminalHistoryDisk?
    var isEnabled: () -> Bool = { AppSettings.shared.restoresTerminalOutput }
    private let clock = ContinuousClock()
    private var lastCaptured: [UUID: ContinuousClock.Instant] = [:]
    private var skippedUntil: [UUID: ContinuousClock.Instant] = [:]
    private var periodicCapture: Task<Void, Never>?

    init(disk: TerminalHistoryDisk?) {
        self.disk = disk
    }

    /// Only a shell the tab's own view started records: a session that
    /// already exists when the view mounts was started to run a command, by
    /// `AgentLauncher` or `RemoteDeviceCatalog`, and an agent tab redraws its
    /// own conversation on resume.
    static func recordsHistory(kind: TabKind, hasExistingSession: Bool) -> Bool {
        kind == .terminal && !hasExistingSession
    }

    /// `tabIDs` is every tab in the store, archived ones included, or nil when
    /// the store could not vouch for that, which keeps orphaned files.
    func start(keeping tabIDs: Set<UUID>?) {
        guard let disk else { return }
        if isEnabled() {
            disk.sweep(keeping: tabIDs)
        } else {
            disk.deleteAll()
        }
        periodicCapture?.cancel()
        periodicCapture = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.captureInterval)
                self?.capturePeriodically(SurfaceManager.shared.recordingSessions)
            }
        }
    }

    func replayCopy(for tabID: UUID) async -> URL? {
        guard isEnabled(), let disk else { return nil }
        return await disk.makeReplayCopy(tabID: tabID)
    }

    /// For a tab about to lose its terminal for any reason. Closing for good
    /// follows with `deleteHistory`.
    func captureBeforeClosing(_ session: TerminalSession?) {
        guard let session else { return }
        capture(session)
        lastCaptured.removeValue(forKey: session.id)
        skippedUntil.removeValue(forKey: session.id)
    }

    func deleteHistory(tabID: UUID) {
        disk?.delete(tabID: tabID)
    }

    func deleteAll() {
        disk?.deleteAll()
    }

    /// Oldest capture first, within one budget. A tab left out keeps its last
    /// checkpoint.
    func captureForTermination(_ sessions: [TerminalSession]) {
        guard let disk else { return }
        let deadline = clock.now + Self.terminationBudget
        for session in oldestCaptureFirst(sessions) {
            guard clock.now < deadline else { break }
            capture(session)
        }
        if !disk.waitForWrites(timeout: Self.terminationWriteTimeout) {
            Log.ghostty.error("Terminal history writes did not finish before quitting")
        }
    }

    /// The wrapper reports no output arrival for an exec surface, so every
    /// pass reads, and the disk's hash decides whether anything is written.
    func capturePeriodically(_ sessions: [TerminalSession]) {
        let start = clock.now
        let due = oldestCaptureFirst(sessions).filter { skippedUntil[$0.id].map { $0 <= start } ?? true }
        for session in due.prefix(Self.sessionsPerPass) {
            guard clock.now - start < Self.passBudget else { break }
            let read = clock.measure { capture(session) }
            if read > Self.passBudget {
                skippedUntil[session.id] = clock.now + Self.slowReadBackoff
                Log.ghostty.info("Terminal history read for tab \(session.id, privacy: .public) took \(read, privacy: .public); skipping it for a while")
            }
        }
    }

    private func capture(_ session: TerminalSession) {
        guard session.recordsHistory, isEnabled(), let disk, let screen = session.screenText() else { return }
        lastCaptured[session.id] = clock.now
        disk.write(screen: screen, tabID: session.id)
    }

    private func oldestCaptureFirst(_ sessions: [TerminalSession]) -> [TerminalSession] {
        sessions
            .filter(\.recordsHistory)
            .sorted { first, second in
                switch (lastCaptured[first.id], lastCaptured[second.id]) {
                case (nil, .some): true
                case let (first?, second?): first < second
                default: false
                }
            }
    }
}
