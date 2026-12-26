import Foundation
import SwiftData
import os

/// Saved output on its way into a new shell.
nonisolated struct TerminalReplay: Equatable {
    /// The file the shell prints, then deletes.
    let copy: URL
    /// The line that ends it.
    let marker: String

    /// Whether `screen` can replace the checkpoint. Until the marker shows up
    /// it may hold only part of the saved output. A user can clear the marker
    /// away, so a shell that has been up for a while counts too.
    func isPrinted(on screen: String, sinceStart elapsed: Duration) -> Bool {
        if screen.split(separator: "\n").contains(where: { $0 == marker }) { return true }
        return elapsed > .seconds(10) && !FileManager.default.fileExists(atPath: copy.path)
    }

    func discard() {
        try? FileManager.default.removeItem(at: copy)
    }
}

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
    /// when the result changed. A capture of the same text still moves the
    /// file's date, which the marker shows and the sweep reads.
    ///
    /// A blank screen keeps the checkpoint: a shell that has not printed yet
    /// looks the same as one with nothing to save.
    func write(screen: String, tabID: UUID, droppingMarker marker: String? = nil) {
        queue.async { [self] in
            guard let text = TerminalHistoryTrimmer.prepare(screen, droppingMarker: marker) else { return }
            let hash = text.hashValue
            let url = file(for: tabID)
            if writtenHashes[tabID] == hash,
               (try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)) != nil {
                return
            }
            do {
                try createHistoryDirectory()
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
    /// it, so a tab never replays a checkpoint that is about to change. The
    /// user is waiting for the shell, so the queue's work speeds up.
    ///
    /// Nil when nothing is saved. Throws when something is but can't be
    /// copied, and then a shell that records would replace it.
    func makeReplay(tabID: UUID) async throws -> TerminalReplay? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { [self] in
                continuation.resume(with: Result { try copyForReplay(tabID: tabID) })
            }
        }
    }

    private func copyForReplay(tabID: UUID) throws -> TerminalReplay? {
        let source = file(for: tabID)
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
        let copy = replayDirectory.appending(path: "\(tabID.uuidString)-\(UUID().uuidString).txt")
        do {
            let data = try Data(contentsOf: source)
            guard !data.isEmpty else { return nil }
            let captured = try FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date
            // The shell prints this as is, so a file changed on disk must not reach it.
            let output = TerminalHistorySanitizer.sanitize(String(decoding: data, as: UTF8.self))
            let marker = Self.replayMarker(capturedAt: captured ?? now())
            try createHistoryDirectory()
            try createPrivateDirectory(replayDirectory)
            guard FileManager.default.createFile(
                atPath: copy.path,
                contents: Data((output + Self.replayFooter(marker: marker)).utf8),
                attributes: [.posixPermissions: 0o600]
            ) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: copy.path]) }
            return TerminalReplay(copy: copy, marker: marker)
        } catch {
            Log.ghostty.error("Could not prepare terminal history for tab \(tabID, privacy: .public): \(error, privacy: .public)")
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
    }

    /// Plain spaces only, so the line reads back from the screen exactly as it
    /// was printed. Formatted times hold a narrow no-break space.
    static func replayMarker(capturedAt date: Date) -> String {
        let formatted = date.formatted(date: .abbreviated, time: .shortened)
        return "Restored from " + String(formatted.map { $0.isWhitespace ? " " : $0 })
    }

    static func replayFooter(marker: String) -> String {
        TerminalHistorySanitizer.reset + TerminalHistorySanitizer.hyperlinkClose
            + "\u{1B}[2m\(marker)\(TerminalHistorySanitizer.reset)\n"
    }

    /// Empties `replay/`, then deletes what an interrupted write left behind,
    /// checkpoints older than `maxAge` and, when `keeping` is known, those of
    /// tabs no longer in it.
    func sweep(keeping tabIDs: Set<UUID>?) {
        queue.async { [self] in
            try? FileManager.default.removeItem(at: replayDirectory)
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            let cutoff = now().addingTimeInterval(-Self.maxAge)
            for url in files {
                let tabID = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let tabID, url.lastPathComponent == file(for: tabID).lastPathComponent,
                   tabIDs?.contains(tabID) ?? true, (modified ?? .distantPast) >= cutoff {
                    continue
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Waits for every write and delete queued so far. False on timeout.
    @discardableResult
    func waitForWrites(timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        // A semaphore doesn't raise the priority of what it waits for, and a
        // busy Mac leaves a utility queue waiting past the timeout.
        queue.async(qos: .userInitiated, flags: .enforceQoS) { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Takes everything named for the tab: replay copies a shell that never
    /// started leaves behind, and what an interrupted write did.
    private func removeCheckpoint(_ tabID: UUID) {
        writtenHashes.removeValue(forKey: tabID)
        for folder in [directory, replayDirectory] {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasPrefix(tabID.uuidString) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Settings says the output is saved only on this Mac, so Time Machine
    /// must skip the folder and everything in it.
    private func createHistoryDirectory() throws {
        try createPrivateDirectory(directory)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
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
    static let commandCaptureInterval: Duration = .seconds(1)
    static let passBudget: Duration = .milliseconds(50)
    static let slowReadBackoff: Duration = .seconds(600)
    static let terminationBudget: Duration = .milliseconds(300)
    static let terminationWriteTimeout: TimeInterval = 1

    private let disk: TerminalHistoryDisk?
    var isEnabled: () -> Bool = { AppSettings.shared.restoresTerminalOutput }
    private let clock = ContinuousClock()
    /// Counts a try that saved nothing, so a session that never can doesn't
    /// hold a place in every pass.
    private var lastTried: [UUID: ContinuousClock.Instant] = [:]
    private var skippedUntil: [UUID: ContinuousClock.Instant] = [:]
    private var periodicCapture: Task<Void, Never>?
    private var trailingCaptures: [UUID: Task<Void, Never>] = [:]

    init(disk: TerminalHistoryDisk?) {
        self.disk = disk
    }

    /// Whether a shell the tab's own view starts records. A terminal that
    /// `AgentLauncher` or `RemoteDeviceCatalog` started to run a command never
    /// does, and an agent tab redraws its own conversation on resume.
    static func recordsHistory(kind: TabKind) -> Bool {
        kind == .terminal
    }

    /// False once `tab` is deleted or its task is archived, when nothing would
    /// ever close the shell.
    static func canStartShell(in tab: TaskTab) -> Bool {
        guard !tab.isDeleted, tab.modelContext != nil, let task = tab.task else { return false }
        return !task.isArchived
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

    func makeReplay(for tabID: UUID) async throws -> TerminalReplay? {
        guard isEnabled(), let disk else { return nil }
        return try await disk.makeReplay(tabID: tabID)
    }

    /// For a tab about to lose its terminal for any reason. Closing for good
    /// follows with `deleteHistory`.
    func captureBeforeClosing(_ session: TerminalSession?) {
        guard let session else { return }
        capture(session)
        session.replay?.discard()
        lastTried.removeValue(forKey: session.id)
        skippedUntil.removeValue(forKey: session.id)
        trailingCaptures.removeValue(forKey: session.id)?.cancel()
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
        for session in oldestCaptureFirst(sessions).filter({ !isBackingOff($0) }).prefix(Self.sessionsPerPass) {
            guard clock.now - start < Self.passBudget else { break }
            captureTimed(session)
        }
    }

    /// Saves what a command is about to cover, since a full-screen program
    /// hides it from every later capture until it exits. That is worth a slow
    /// read, so `slowReadBackoff` doesn't apply.
    func commandBoundaryReached(in session: TerminalSession) {
        guard session.recordsHistory, session.isAtCommandBoundary(), trailingCaptures[session.id] == nil else { return }
        let wait = Self.commandCaptureDelay(lastTried: lastTried[session.id], now: clock.now)
        guard wait > .zero else { return captureTimed(session) }
        trailingCaptures[session.id] = Task { [weak self, weak session] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, let session else { return }
            trailingCaptures[session.id] = nil
            captureTimed(session)
        }
    }

    static func commandCaptureDelay(lastTried: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Duration {
        guard let lastTried else { return .zero }
        return max(.zero, commandCaptureInterval - (now - lastTried))
    }

    private func isBackingOff(_ session: TerminalSession) -> Bool {
        skippedUntil[session.id].map { $0 > clock.now } ?? false
    }

    private func captureTimed(_ session: TerminalSession) {
        let read = clock.measure { capture(session) }
        Log.ghostty.debug("Terminal history read for tab \(session.id, privacy: .public) took \(read, privacy: .public)")
        guard read > Self.passBudget else { return }
        skippedUntil[session.id] = clock.now + Self.slowReadBackoff
        Log.ghostty.info("Skipping terminal history for tab \(session.id, privacy: .public) for a while: its read took \(read, privacy: .public)")
    }

    private func capture(_ session: TerminalSession) {
        guard session.recordsHistory, isEnabled(), let disk else { return }
        lastTried[session.id] = clock.now
        guard let screen = session.newestOutput(
            lines: TerminalHistoryTrimmer.maxLines,
            maxBytes: TerminalHistoryTrimmer.maxBytes
        ) else { return }
        if let replay = session.replay, !session.hasPrintedReplay {
            guard replay.isPrinted(on: screen, sinceStart: clock.now - session.createdAt) else { return }
            session.hasPrintedReplay = true
        }
        disk.write(screen: screen, tabID: session.id, droppingMarker: session.replay?.marker)
    }

    private func oldestCaptureFirst(_ sessions: [TerminalSession]) -> [TerminalSession] {
        sessions
            .filter(\.recordsHistory)
            .sorted { first, second in
                switch (lastTried[first.id], lastTried[second.id]) {
                case (nil, .some): true
                case let (first?, second?): first < second
                default: false
                }
            }
    }
}
