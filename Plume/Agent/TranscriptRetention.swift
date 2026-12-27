import Foundation

/// Claude Code's `cleanupPeriodDays`: how long it keeps the transcripts Plume
/// resumes chats from.
///
/// Claude Code takes the value from the highest of managed settings,
/// `--settings`, a project's `settings.local.json`, its `settings.json` and
/// the user's `settings.json`, and defaults to 30. Plume passes no such key
/// with `--settings`, and writes only the user's file.
///
/// One sweep covers every project's transcripts, with the value of the folder
/// the session runs in, so a short project value deletes other projects' too.
nonisolated enum TranscriptRetention {
    static let key = "cleanupPeriodDays"
    static let defaultDays = 30
    /// The value Claude Code's settings reference suggests for long retention.
    static let longDays = 3650

    struct Sources: Sendable {
        var userSettingsPath: String
        /// The system folder holding `managed-settings.json`.
        var managedDirectory: String
        /// Where Claude Code caches settings from the claude.ai admin console.
        var serverManagedPath: String
        /// MDM property lists, the one that wins a key first.
        var managedPreferencePaths: [String]
        /// `CLAUDE_CONFIG_DIR` as the login shell sets it: empty when unset,
        /// nil when the shell couldn't be asked.
        var shellConfigDirectory: @Sendable () async -> String?

        static var current: Sources {
            var path = ClaudeCodeSettingsResolver.defaultSettingsPath
            var managed = "/Library/Application Support/ClaudeCode"
            #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            if let override = environment["PLUME_CLAUDE_SETTINGS_PATH"], !override.isEmpty {
                path = override
            }
            if let override = environment["PLUME_CLAUDE_MANAGED_DIR"], !override.isEmpty {
                managed = override
            }
            #endif
            // The test host never reads the developer's own settings.
            let isTesting = NSClassFromString("XCTestCase") != nil
            if isTesting {
                path = NSTemporaryDirectory() + "plume-test-claude/settings.json"
            }
            let preferences = "/Library/Managed Preferences"
            return Sources(
                userSettingsPath: path,
                managedDirectory: managed,
                serverManagedPath: (path as NSString).deletingLastPathComponent + "/remote-settings.json",
                managedPreferencePaths: [
                    "\(preferences)/\(NSUserName())/com.anthropic.claudecode.plist",
                    "\(preferences)/com.anthropic.claudecode.plist",
                ],
                shellConfigDirectory: { isTesting ? "" : await loginShellConfigDirectory() }
            )
        }
    }

    /// What one settings file says about the key.
    enum FileValue: Equatable, Sendable {
        case unset
        case days(Int)
        /// Not a whole number of at least 1, which Claude Code rejects.
        case rejected
        /// The file exists but isn't a JSON object Plume can read.
        case unreadable
    }

    struct ProjectOverride: Equatable, Sendable {
        var path: String
        var days: Int
    }

    struct Reading: Equatable, Sendable {
        var userSettingsPath: String
        /// Where `userSettingsPath` leads, when it is a symlink.
        var linkTarget: String?
        var user: FileValue
        var managedDays: Int?
        /// Every project's own value. Empty under managed settings, which
        /// they can't override.
        var projectSettings: [ProjectOverride]
        /// Set when the shell may point Claude Code at settings Plume doesn't
        /// read.
        var shellRefusal: WriteError?

        /// The project settings that keep transcripts for less than `days`.
        func projects(below days: Int) -> [ProjectOverride] {
            projectSettings.filter { $0.days < days }
        }

        /// The days outside any project that sets its own. Nil when Plume
        /// can't tell.
        var effectiveDays: Int? {
            if let managedDays { return managedDays }
            guard shellRefusal == nil else { return nil }
            switch user {
            case .unset: return TranscriptRetention.defaultDays
            case .days(let days): return days
            case .rejected, .unreadable: return nil
            }
        }

        var canKeepLonger: Bool {
            managedDays == nil && shellRefusal == nil && user != .unreadable
                && (effectiveDays ?? 0) < TranscriptRetention.longDays
        }

        /// Whether to offer the button. A shell that didn't answer keeps it,
        /// since clicking asks again.
        var offersToKeepLonger: Bool {
            var answered = self
            if shellRefusal == .unknownConfig { answered.shellRefusal = nil }
            return answered.canKeepLonger
        }

        /// Whether the user has never chosen a value, which is the only case
        /// Plume brings up on its own.
        var isUntouched: Bool { managedDays == nil && shellRefusal == nil && user == .unset }
    }

    /// Reads files, so call off the main actor.
    static func read(_ sources: Sources, projectFolders: [String] = []) -> Reading {
        let path = sources.userSettingsPath
        let target = followingLinks(path)
        let managed = managedDays(sources)
        let projects = managed == nil ? projectSettings(projectFolders, userFile: target) : []
        return Reading(
            userSettingsPath: path,
            linkTarget: target == path ? nil : target,
            user: isLink(target) ? .unreadable : value(inFileAt: path),
            managedDays: managed,
            projectSettings: projects
        )
    }

    /// The value that applies in each project. Claude Code reads
    /// `settings.local.json` at the main checkout's root ahead of the one in
    /// the folder it runs in, and either ahead of the folder's `settings.json`.
    private static func projectSettings(_ folders: [String], userFile: String) -> [ProjectOverride] {
        var found: [ProjectOverride] = []
        var seen: Set<String> = []
        for folder in folders.sorted() {
            let root = GitRunner.checkoutFacts(containing: folder)?.projectRoot
            let files = [(root, "settings.local.json"), (folder, "settings.local.json"), (folder, "settings.json")]
            for case (let directory?, let name) in files where directory != NSHomeDirectory() {
                let file = "\(directory)/.claude/\(name)"
                guard followingLinks(file) != userFile, case .days(let days) = value(inFileAt: file) else { continue }
                if seen.insert(followingLinks(file)).inserted {
                    found.append(ProjectOverride(path: file, days: days))
                }
                break
            }
        }
        return found
    }

    static func value(inFileAt path: String) -> FileValue {
        guard FileManager.default.fileExists(atPath: path) else { return .unset }
        guard let data = FileManager.default.contents(atPath: path) else { return .unreadable }
        if data.allSatisfy(JSONObjectLayout.isWhitespace) { return .unset }
        guard let layout = JSONObjectLayout(data) else { return .unreadable }
        // The last of duplicate keys wins, as in Claude Code's parser.
        guard let member = layout.members.last(where: { $0.key == key }) else { return .unset }
        let slice = Data([UInt8](data)[member.value])
        let raw = try? JSONSerialization.jsonObject(with: slice, options: .fragmentsAllowed)
        return raw.flatMap(days(from:)).map(FileValue.days) ?? .rejected
    }

    private static func days(from raw: Any) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue >= 1, let days = Int(exactly: number.doubleValue)
        else { return nil }
        return days
    }

    /// The managed sources in Claude Code's order: the admin console, then an
    /// MDM profile, then the system folder's files. The highest source with
    /// any policy key supplies the whole policy, unless the highest one says
    /// `managedSourcesBehavior: "merge"`, which lets a lower one fill the key.
    private static func managedDays(_ sources: Sources) -> Int? {
        let controlKeys: Set<String> = ["managedSourcesBehavior", "wslInheritsWindowsSettings"]
        let delivered = [
            object(atPath: sources.serverManagedPath),
            preferences(sources.managedPreferencePaths),
            managedFiles(sources.managedDirectory),
        ].filter { source in
            source["managedSourcesBehavior"] != nil || source.keys.contains { !controlKeys.contains($0) }
        }
        let merges = delivered.first?["managedSourcesBehavior"] as? String == "merge"
        let policies = delivered.filter { source in source.keys.contains { !controlKeys.contains($0) } }
        return (merges ? policies : Array(policies.prefix(1)))
            .lazy.compactMap { $0[key].flatMap(days(from:)) }.first
    }

    private static func object(atPath path: String) -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path), JSONObjectLayout(data) != nil else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func preferences(_ paths: [String]) -> [String: Any] {
        paths.reduce(into: [:]) { merged, path in
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
            else { return }
            merged.merge(plist) { higher, _ in higher }
        }
    }

    /// The base file and its drop-ins, a later one winning a key.
    private static func managedFiles(_ directory: String) -> [String: Any] {
        let dropInDirectory = directory + "/managed-settings.d"
        let dropIns = ((try? FileManager.default.contentsOfDirectory(atPath: dropInDirectory)) ?? [])
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted()
            .map { "\(dropInDirectory)/\($0)" }
        return ([directory + "/managed-settings.json"] + dropIns).reduce(into: [:]) { merged, file in
            merged.merge(object(atPath: file)) { _, later in later }
        }
    }

    /// Why a write to `userSettingsPath` wouldn't reach Claude Code as the
    /// user's shell starts it.
    static func shellRefusal(_ sources: Sources) async -> WriteError? {
        guard let directory = await sources.shellConfigDirectory() else { return .unknownConfig }
        if directory.isEmpty { return nil }
        let edited = URL(fileURLWithPath: sources.userSettingsPath).deletingLastPathComponent()
        let used = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath)
        guard used.standardizedFileURL.path != edited.standardizedFileURL.path else { return nil }
        return .movedConfig((directory as NSString).abbreviatingWithTildeInPath)
    }

    private static func loginShellConfigDirectory() async -> String? {
        let script = #"printf '\nPLUME_CONFIG\0%s\0' "$CLAUDE_CONFIG_DIR""#
        let command = "exec /bin/sh -c \(shellQuoted(script))"
        guard let result = try? await ChildProcess.run(
            executable: "/bin/sh",
            arguments: ["-c", LoginShellCommand.wrap(command)],
            environment: LoginShellCommand.childEnvironment(overrides: [:]),
            workingDirectory: NSHomeDirectory(),
            timeout: .seconds(15)
        ), !result.timedOut, result.status == 0 else { return nil }
        let fields = result.stdout.components(separatedBy: "\nPLUME_CONFIG\0")
        return fields.count > 1 ? fields.last?.components(separatedBy: "\0").first : nil
    }

    // MARK: - Writing

    enum WriteError: Error, Equatable, LocalizedError {
        case managed(Int)
        case movedConfig(String)
        case unknownConfig
        case unreadable(String)
        case changed(String)
        case readOnly(String)
        case linkLoop(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .managed(let days):
                "Nothing changed. Your organization sets this to \(TranscriptRetentionText.days(days)), which overrides your settings."
            case .movedConfig(let directory):
                "Nothing changed. Your shell sets CLAUDE_CONFIG_DIR, so Claude Code reads its settings from \(directory), which Plume doesn't edit."
            case .unknownConfig:
                "Nothing changed. Plume couldn't check your shell for CLAUDE_CONFIG_DIR. Try again."
            case .unreadable(let path):
                "Nothing changed. \(path) isn't valid JSON, so Plume can't edit it safely."
            case .changed(let path):
                "Nothing changed. \(path) changed in the meantime. Try again."
            case .readOnly(let path):
                "Nothing changed. \(path) is read-only."
            case .linkLoop(let path):
                "Nothing changed. \(path) is a link that leads to no file."
            case .failed(let reason):
                "Nothing changed. \(reason)"
            }
        }
    }

    /// Sets the key in the user's settings file, leaving the rest of its text
    /// as it is. Call only on the user's explicit click, with the reading the
    /// user confirmed.
    static func write(days: Int, confirmed: Reading, _ sources: Sources) throws(WriteError) {
        if let managed = managedDays(sources) { throw .managed(managed) }
        let manager = FileManager.default
        let file = followingLinks(sources.userSettingsPath)
        let shown = (file as NSString).abbreviatingWithTildeInPath
        if isLink(file) { throw .linkLoop(shown) }
        guard file == confirmed.linkTarget ?? confirmed.userSettingsPath,
              value(inFileAt: file) == confirmed.user
        else { throw .changed(shown) }
        let exists = manager.fileExists(atPath: file)
        let original = exists ? manager.contents(atPath: file) : Data()
        guard let original, let updated = setting(days: days, in: original) else { throw .unreadable(shown) }
        // A rename would replace a file the user has locked.
        if exists, !manager.isWritableFile(atPath: file) { throw .readOnly(shown) }

        let directory = (file as NSString).deletingLastPathComponent
        let temporary = "\(directory)/.\((file as NSString).lastPathComponent).plume-\(UUID().uuidString)"
        let permissions = (try? manager.attributesOfItem(atPath: file)[.posixPermissions]) ?? 0o600
        do {
            try manager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            throw .failed(error.localizedDescription)
        }
        guard manager.createFile(atPath: temporary, contents: updated, attributes: [.posixPermissions: permissions])
        else { throw .failed("Plume couldn't create a file in \(directory).") }
        defer { try? manager.removeItem(atPath: temporary) }
        if exists { copyfile(file, temporary, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) }

        guard manager.fileExists(atPath: file) == exists, !exists || manager.contents(atPath: file) == original
        else { throw .changed(shown) }
        guard rename(temporary, file) == 0 else { throw .failed(String(cString: strerror(errno))) }
    }

    /// `data` with the key set to `days`, or nil when it isn't a JSON object.
    static func setting(days: Int, in data: Data) -> Data? {
        let entry = Data("\"\(key)\": \(days)".utf8)
        if data.allSatisfy(JSONObjectLayout.isWhitespace) {
            return Data("{\n  ".utf8) + entry + Data("\n}\n".utf8)
        }
        guard let layout = JSONObjectLayout(data) else { return nil }
        var bytes = [UInt8](data)
        let existing = layout.members.filter { $0.key == key }
        if !existing.isEmpty {
            for member in existing.reversed() {
                bytes.replaceSubrange(member.value, with: Array("\(days)".utf8))
            }
        } else if let last = layout.members.last {
            // The new member sits as the last one does.
            var start = last.keyStart
            while JSONObjectLayout.isWhitespace(bytes[start - 1]) { start -= 1 }
            let gap = start == last.keyStart ? [UInt8(ascii: " ")] : Array(bytes[start..<last.keyStart])
            bytes.insert(contentsOf: [UInt8(ascii: ",")] + gap + entry, at: last.value.upperBound)
        } else {
            bytes.replaceSubrange((layout.openBrace + 1)..<layout.closeBrace, with: Data("\n  ".utf8) + entry + Data("\n".utf8))
        }
        return Data(bytes)
    }

    private static func isLink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    /// The file `path` leads to through any symlinks, even a dangling one, so
    /// a write replaces that file and leaves the link.
    static func followingLinks(_ path: String) -> String {
        var current = path
        for _ in 0..<16 {
            guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else { break }
            current = destination.hasPrefix("/")
                ? destination
                : URL(fileURLWithPath: (current as NSString).deletingLastPathComponent)
                    .appendingPathComponent(destination).standardizedFileURL.path
        }
        return current
    }
}
