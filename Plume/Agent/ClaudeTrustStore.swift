import Foundation

/// Claude Code's own record of which directories the user has accepted the
/// folder-trust prompt for, in `~/.claude.json`'s
/// `projects.<absolute path>.hasTrustDialogAccepted`.
///
/// Plume writes the flag only through `grantTrust(to:)`, and only on the
/// user's explicit click, which is the consent the prompt asks for. Launching
/// never writes it: a launch that granted trust would skip the very question
/// the prompt exists to ask.
nonisolated enum ClaudeTrustStore {
    enum GrantError: Error, Equatable, LocalizedError {
        case unreadable
        /// The file isn't JSON, or a value on the way to the flag isn't an
        /// object. The file is left as it was rather than rewritten around
        /// something Plume doesn't understand.
        case malformed
        /// The folder is the home folder, `/`, or just below `/` or `/Users`,
        /// where trust would cover far more than one project.
        case tooBroad
        case writeFailed(String)
        /// Something else rewrote the file on every attempt, before Plume's
        /// write could land.
        case keptChanging
        /// A re-read after the write doesn't show the flag, most likely
        /// because a running `claude` rewrote the file in between.
        case didNotPersist

        var errorDescription: String? {
            switch self {
            case .unreadable: "Couldn't read ~/.claude.json."
            case .malformed: "~/.claude.json isn't in a format Plume can safely change."
            case .tooBroad: "This folder is too broad to trust from Plume."
            case let .writeFailed(reason): "Couldn't write ~/.claude.json: \(reason)"
            case .keptChanging: "~/.claude.json kept changing while Plume tried to write it. Try again."
            case .didNotPersist: "Claude Code overwrote the change. Try again, or answer the prompt in a terminal tab."
            }
        }
    }

    static var defaultPath: String {
        NSHomeDirectory() + "/.claude.json"
    }

    /// Whether Claude Code will run in `path` without asking.
    ///
    /// Trust is inherited: the CLI prompts for a directory only when neither
    /// it nor any ancestor has been accepted, and it records nothing for the
    /// nested directory afterwards. Probing the real CLI in a fresh folder
    /// under a trusted repository confirms both halves — it answers normally
    /// and leaves no `projects` entry behind. An exact-path lookup therefore
    /// calls every worktree under `<repo>/.plume/worktrees` untrusted.
    ///
    /// The nearest ancestor with an explicit flag wins, so a directory the
    /// user declined stays untrusted even inside a trusted parent. A missing
    /// file, no entry anywhere up the chain, or malformed JSON all read as
    /// untrusted — each means the real answer is unknown.
    ///
    /// The CLI works in the folder `path` resolves to, so an entry counts only
    /// when that folder is inside the one the entry resolves to. Otherwise a
    /// symlink in a trusted repository would carry its trust anywhere.
    static func isTrusted(_ path: String, claudeJSONPath: String = defaultPath) -> Bool {
        guard let data = FileManager.default.contents(atPath: claudeJSONPath) else { return false }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        guard let projects = root["projects"] as? [String: Any] else { return false }

        let folder = resolved(path)
        var answers: [String: Bool] = [:]
        for candidate in selfAndAncestors(of: path) + ancestors(ofResolved: folder) {
            guard let entry = projects[candidate] as? [String: Any],
                  let accepted = entry["hasTrustDialogAccepted"] as? Bool
            else { continue }
            // Two spellings of one folder can disagree. The user accepted it
            // under one, so it stays trusted.
            answers[resolved(candidate), default: false] = accepted || answers[resolved(candidate)] == true
        }
        return ancestors(ofResolved: folder).lazy.compactMap { answers[$0] }.first ?? false
    }

    /// Whether trusting `path` would cover far more than one project, in
    /// either its spelled or its resolved form. Plume never grants these.
    static func isTooBroadToGrant(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let homeForms = Set(forms(of: home))
        return forms(of: path).contains { form in
            let parent = (form as NSString).deletingLastPathComponent
            return form == "/" || homeForms.contains(form) || parent == "/" || parent == "/Users"
        }
    }

    /// The keys `path` is recorded under: as spelled, and resolved through
    /// symlinks when that differs. Plume looks the folder up by the first and
    /// Claude Code by its resolved working directory, so both must agree.
    static func trustKeys(for path: String) -> [String] {
        forms(of: path)
    }

    /// `grantTrust(to:)` off the main actor, for a user's click. Nil once
    /// `path` is trusted, whether it already was or is now.
    static func grantTrustInBackground(to path: String) async -> GrantError? {
        await Task.detached { () -> GrantError? in
            guard !isTrusted(path) else { return nil }
            do throws(GrantError) {
                try grantTrust(to: path)
                return nil
            } catch {
                return error
            }
        }.value
    }

    /// Records that the user trusts exactly `path`, not an ancestor, then
    /// re-reads the file to confirm the flag stuck.
    ///
    /// Running `claude` processes rewrite the file often, so this writes the
    /// new file beside the old one first, then renames it over the old one
    /// only if the old one is unchanged since it was read, starting over
    /// otherwise. Every other key is kept, and so are the file's permissions.
    /// The rewrite reformats numbers and whitespace, reorders keys and drops
    /// extended attributes. The file can be megabytes long, so call this off
    /// the main actor.
    static func grantTrust(
        to path: String,
        claudeJSONPath: String = defaultPath,
        home: String = NSHomeDirectory()
    ) throws(GrantError) {
        guard !isTooBroadToGrant(path, home: home) else { throw .tooBroad }
        let file = URL(fileURLWithPath: claudeJSONPath).resolvingSymlinksInPath()
        let keys = trustKeys(for: path)
        for _ in 0..<3 {
            guard let before = identity(of: file.path),
                  let original = FileManager.default.contents(atPath: file.path)
            else { throw .unreadable }
            let temporary = try writeSibling(of: file, with: settingTrust(in: original, forKeys: keys))
            guard identity(of: file.path) == before,
                  FileManager.default.contents(atPath: file.path) == original
            else {
                try? FileManager.default.removeItem(at: temporary)
                continue
            }
            guard rename(temporary.path, file.path) == 0 else {
                let reason = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: temporary)
                throw .writeFailed(reason)
            }
            let written = FileManager.default.contents(atPath: file.path)
            guard keys.allSatisfy({ hasExplicitTrust($0, in: written) }) else { throw .didNotPersist }
            return
        }
        throw .keptChanging
    }

    static func settingTrust(in data: Data, forKeys keys: [String]) throws(GrantError) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw .malformed }
        var projects: [String: Any] = [:]
        if let existing = root["projects"] {
            guard let existing = existing as? [String: Any] else { throw .malformed }
            projects = existing
        }
        for key in keys {
            var entry: [String: Any] = [:]
            if let existing = projects[key] {
                guard let existing = existing as? [String: Any] else { throw .malformed }
                entry = existing
            }
            entry["hasTrustDialogAccepted"] = true
            projects[key] = entry
        }
        root["projects"] = projects
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes]
        ) else { throw .malformed }
        return data
    }

    private static func hasExplicitTrust(_ key: String, in data: Data?) -> Bool {
        guard let data,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let projects = root["projects"] as? [String: Any],
              let entry = projects[key] as? [String: Any]
        else { return false }
        return entry["hasTrustDialogAccepted"] as? Bool == true
    }

    /// `path` standardized, then its `realpath` when that exists and differs.
    /// `standardizedFileURL` keeps symlinks and even strips `/private`, so it
    /// alone can name a folder differently from the CLI's working directory.
    private static func forms(of path: String) -> [String] {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let resolved = realpath(standardized, nil) else { return [standardized] }
        defer { free(resolved) }
        let real = String(cString: resolved)
        return real == standardized ? [standardized] : [standardized, real]
    }

    /// `path` with every symlink followed, `/private` kept. A part that
    /// doesn't exist yet stays as spelled.
    private static func resolved(_ path: String) -> String {
        var existing = URL(fileURLWithPath: path).standardizedFileURL.path
        var missing: [String] = []
        while existing != "/" {
            if let real = realpath(existing, nil) {
                defer { free(real) }
                return ([String(cString: real)] + missing.reversed()).joined(separator: "/")
            }
            missing.append((existing as NSString).lastPathComponent)
            existing = (existing as NSString).deletingLastPathComponent
        }
        return "/" + missing.reversed().joined(separator: "/")
    }

    /// `selfAndAncestors` without `standardizedFileURL`, which strips the
    /// `/private` a resolved path needs.
    private static func ancestors(ofResolved path: String) -> [String] {
        var result = [path]
        while let last = result.last, last != "/" {
            result.append((last as NSString).deletingLastPathComponent)
        }
        return result
    }

    private struct FileIdentity: Equatable {
        let inode: UInt64
        let size: Int64
        let modified: timespec

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.inode == rhs.inode && lhs.size == rhs.size
                && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
        }
    }

    private static func identity(of path: String) -> FileIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(inode: info.st_ino, size: info.st_size, modified: info.st_mtimespec)
    }

    /// A temporary file beside `file`, with its permissions, ready to be
    /// renamed over it so a reader sees the old file or the new one and never
    /// a partial write.
    private static func writeSibling(of file: URL, with data: Data) throws(GrantError) -> URL {
        let manager = FileManager.default
        let temporary = file.deletingLastPathComponent()
            .appendingPathComponent(".\(file.lastPathComponent).plume-\(UUID().uuidString)")
        let permissions = (try? manager.attributesOfItem(atPath: file.path)[.posixPermissions]) ?? 0o600
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: permissions]) else {
            throw .writeFailed("couldn't create a temporary file beside it")
        }
        return temporary
    }

    /// `path` and every directory above it, nearest first.
    static func selfAndAncestors(of path: String) -> [String] {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var result = [url.path]
        while url.path != "/" {
            url = url.deletingLastPathComponent()
            result.append(url.path)
        }
        return result
    }
}
