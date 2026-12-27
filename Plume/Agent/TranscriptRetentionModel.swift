import AppKit
import Foundation
import Observation
import SwiftData

/// What Settings and Home show of Claude Code's transcript retention, read off
/// the main actor.
@Observable
final class TranscriptRetentionModel {
    static let shared = TranscriptRetentionModel()

    private(set) var reading: TranscriptRetention.Reading?
    private(set) var error: String?
    /// The result of the last write, for VoiceOver.
    private(set) var confirmation: String?
    /// From a click until its confirmation opens, and while writing.
    private(set) var isBusy = false
    /// What the open confirmation describes. The write refuses if the file no
    /// longer matches it.
    private(set) var confirming: TranscriptRetention.Reading?
    private(set) var hasFinishedClaudeTurn = false

    typealias Read = @Sendable (TranscriptRetention.Sources, [String]) -> TranscriptRetention.Reading

    @ObservationIgnored private let sources: TranscriptRetention.Sources
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let isOfferDismissed: () -> Bool
    /// The shell is asked once, and again only if it didn't answer.
    @ObservationIgnored private var shellAnswer: (refusal: TranscriptRetention.WriteError?, settled: Bool)?
    /// Kept so a refresh with no context still names the projects.
    @ObservationIgnored private var folders: [String] = []
    /// Bumped by each read, so an older one can't land after a newer one.
    @ObservationIgnored private var generation = 0

    init(
        sources: TranscriptRetention.Sources = .current,
        read: @escaping Read = { TranscriptRetention.read($0, projectFolders: $1) },
        isOfferDismissed: @escaping () -> Bool = { AppSettings.shared.transcriptRetentionOfferDismissed }
    ) {
        self.sources = sources
        self.read = read
        self.isOfferDismissed = isOfferDismissed
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.appActivated() } }
        }
    }

    /// Home's offer waits for a finished turn, so it never greets a launch.
    var offersOnHome: Bool {
        hasFinishedClaudeTurn && reading?.isUntouched == true && !isOfferDismissed()
    }

    func claudeTurnFinished() {
        guard !hasFinishedClaudeTurn, !isOfferDismissed() else { return }
        hasFinishedClaudeTurn = true
        Task { await refresh() }
    }

    /// Drops what an earlier click reported.
    func clearResult() {
        error = nil
        confirmation = nil
    }

    /// The user may have changed their shell profile while away.
    func appActivated() async {
        guard shellAnswer?.refusal != nil else { return }
        shellAnswer = nil
        await update()
    }

    /// `context` adds the projects whose own settings may keep less.
    func refresh(context: ModelContext? = nil) async {
        if let context { folders = Self.claudeFolders(context) }
        await update()
    }

    /// Reads again for a confirmation. False when there is nothing to confirm,
    /// with `error` saying why if the write would be refused.
    func ask(context: ModelContext? = nil) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        clearResult()
        let refusal = await TranscriptRetention.shellRefusal(sources)
        remember(refusal)
        if let refusal {
            await update()
            error = refusal.errorDescription
            return false
        }
        if let context { folders = Self.claudeFolders(context) }
        let fresh = await update()
        confirming = fresh
        return fresh.canKeepLonger
    }

    /// Writes what `ask` showed. Call only from the confirmation's button.
    func keepLonger() async {
        guard let confirmed = confirming else { return }
        confirming = nil
        isBusy = true
        defer { isBusy = false }
        let sources = sources
        var failure = await TranscriptRetention.shellRefusal(sources)
        if failure == nil {
            failure = await Task.detached { () -> TranscriptRetention.WriteError? in
                do throws(TranscriptRetention.WriteError) {
                    try TranscriptRetention.write(days: TranscriptRetention.longDays, confirmed: confirmed, sources)
                    return nil
                } catch {
                    return error
                }
            }.value
        }
        let written = await update()
        error = failure?.errorDescription
        if failure == nil { confirmation = TranscriptRetentionText.offerAccepted(written) }
    }

    private func remember(_ refusal: TranscriptRetention.WriteError?) {
        shellAnswer = (refusal, refusal != .unknownConfig)
    }

    @discardableResult
    private func update() async -> TranscriptRetention.Reading {
        generation += 1
        let started = generation
        let sources = sources, folders = folders, read = read
        if shellAnswer?.settled != true {
            remember(await TranscriptRetention.shellRefusal(sources))
        }
        var new = await Task.detached { read(sources, folders) }.value
        new.shellRefusal = shellAnswer?.refusal
        if started == generation, new != reading {
            reading = new
            error = nil
        }
        return new
    }

    private static func claudeFolders(_ context: ModelContext) -> [String] {
        let tabs = (try? context.fetch(FetchDescriptor<TaskTab>())) ?? []
        let claude = tabs.filter { $0.kind == .agent && $0.provider == .claudeCode }
        return Array(Set(claude.flatMap { [TabDirectoryStore.shared.directory(for: $0), $0.repoPath].compactMap { $0 } }))
    }
}

/// The words for a reading, apart from the views so they can be tested.
nonisolated enum TranscriptRetentionText {
    static let confirmationTitle = "Keep Claude Code chats for 10 years?"
    static let offerTitle = "Keep your chats longer"
    static let offerBody = "Claude Code deletes chats you haven't used for 30 days. After that, you can't read or continue them in Plume."
    static let offerDeclined = "You can still do this in Settings\u{00A0}▸\u{00A0}Agents"

    static func offerAccepted(_ reading: TranscriptRetention.Reading) -> String {
        let kept = "Claude Code will keep chats for \(days(TranscriptRetention.longDays))"
        return reading.projects(below: TranscriptRetention.longDays).isEmpty
            ? kept : kept + ", unless you use it in a project that keeps less. See Settings\u{00A0}▸\u{00A0}Agents."
    }

    static func days(_ days: Int) -> String {
        if days.isMultiple(of: 365) {
            return days == 365 ? "1 year" : "\((days / 365).formatted()) years"
        }
        return days == 1 ? "1 day" : "\(days.formatted()) days"
    }

    private static func short(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    static func status(_ reading: TranscriptRetention.Reading) -> String {
        let consequence = "After that, Plume can't resume them."
        if let managed = reading.managedDays {
            return "Your organization sets this. Claude Code deletes chats you haven't used for \(days(managed)). \(consequence)"
        }
        switch reading.shellRefusal {
        case .movedConfig(let directory):
            return "Your shell sets CLAUDE_CONFIG_DIR, so Claude Code reads its settings from \(directory). Plume doesn't read or change them."
        case .some:
            return "Plume couldn't check your shell for CLAUDE_CONFIG_DIR, so it can't say how long Claude Code keeps chats."
        case nil:
            break
        }
        let file = short(reading.userSettingsPath)
        switch reading.user {
        case .unset:
            return "Claude Code deletes chats you haven't used for \(days(TranscriptRetention.defaultDays)) (its default). \(consequence)"
        case .days(let count) where count >= TranscriptRetention.longDays:
            var kept = "Claude Code keeps chats for \(days(count)) after you last use them"
            kept += reading.projects(below: count).isEmpty ? "." : ", unless you use it in a project below."
            return kept + " To change this, edit cleanupPeriodDays in \(file)."
        case .days(let count):
            return "Claude Code deletes chats you haven't used for \(days(count)). \(consequence)"
        case .rejected:
            return "Claude Code rejects the cleanupPeriodDays in \(file), and deletes no chats until it's fixed."
        case .unreadable:
            return "Plume can't read \(file) as JSON, so it can't change how long chats are kept."
        }
    }

    /// Claude Code's sweep covers every project, with the value of the folder
    /// it runs in. One path per line.
    static func overrides(_ reading: TranscriptRetention.Reading, below limit: Int) -> String? {
        let projects = reading.projects(below: limit)
        guard !projects.isEmpty else { return nil }
        let intro = projects.count == 1
            ? "One project keeps chats for less time. Using Claude Code there can delete older chats from every project:"
            : "These projects keep chats for less time. Using Claude Code in any of them can delete older chats from every project:"
        var lines = [intro] + projects.prefix(3).map { "\(short($0.path)) (\(days($0.days)))" }
        if projects.count > 3 { lines.append("and \(projects.count - 3) more") }
        return lines.joined(separator: "\n")
    }

    /// Names the file and the exact change.
    static func confirmation(_ reading: TranscriptRetention.Reading) -> String {
        var file = short(reading.userSettingsPath)
        if let target = reading.linkTarget { file += " (a link to \(short(target)))" }
        let long = TranscriptRetention.longDays
        let change = switch reading.user {
        case .days(let count): "change \"cleanupPeriodDays\" from \(count) to \(long) in \(file)"
        case .rejected: "replace the value of \"cleanupPeriodDays\" with \(long) in \(file)"
        case .unset, .unreadable: "add \"cleanupPeriodDays\": \(long) to \(file)"
        }
        let message = "Plume will \(change) and leave the rest of the file alone. This also applies to Claude Code outside Plume. Saved chats and other session data will use more disk space over time. Chats already deleted can't be recovered."
        let warning = overrides(reading, below: long)
            ?? "A project with its own shorter setting can still delete chats sooner."
        return "\(message)\n\n\(warning)"
    }
}
