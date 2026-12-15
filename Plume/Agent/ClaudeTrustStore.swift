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
        case writeFailed(String)
        /// A re-read doesn't show the flag, most likely because a running
        /// `claude` rewrote the file in between.
        case didNotPersist

        var errorDescription: String? {
            switch self {
            case .unreadable: "Couldn't read ~/.claude.json."
            case .malformed: "~/.claude.json isn't in a format Plume can safely change."
            case let .writeFailed(reason): "Couldn't write ~/.claude.json: \(reason)"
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
    static func isTrusted(_ path: String, claudeJSONPath: String = defaultPath) -> Bool {
        guard let data = FileManager.default.contents(atPath: claudeJSONPath) else { return false }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        guard let projects = root["projects"] as? [String: Any] else { return false }

        for candidate in selfAndAncestors(of: path) {
            guard let entry = projects[candidate] as? [String: Any],
                  let accepted = entry["hasTrustDialogAccepted"] as? Bool
            else { continue }
            return accepted
        }
        return false
    }

    /// Records that the user trusts exactly `path`, not an ancestor, then
    /// re-reads the file to confirm the flag stuck.
    ///
    /// Running `claude` processes rewrite the file often, so this keeps the
    /// read-to-rename window short, starts over if the file changed while it
    /// was being edited, and replaces it atomically. Every other key is kept,
    /// and so are the file's permissions. The file can be megabytes long, so
    /// call this off the main actor.
    static func grantTrust(to path: String, claudeJSONPath: String = defaultPath) throws(GrantError) {
        let file = URL(fileURLWithPath: claudeJSONPath).resolvingSymlinksInPath()
        let key = URL(fileURLWithPath: path).standardizedFileURL.path
        for _ in 0..<3 {
            guard let original = FileManager.default.contents(atPath: file.path) else { throw .unreadable }
            let updated = try settingTrust(in: original, forKey: key)
            guard FileManager.default.contents(atPath: file.path) == original else { continue }
            try replace(file, with: updated)
            guard hasExplicitTrust(key, in: FileManager.default.contents(atPath: file.path)) else {
                throw .didNotPersist
            }
            return
        }
        throw .didNotPersist
    }

    static func settingTrust(in data: Data, forKey key: String) throws(GrantError) -> Data {
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw .malformed }
        var projects: [String: Any] = [:]
        if let existing = root["projects"] {
            guard let existing = existing as? [String: Any] else { throw .malformed }
            projects = existing
        }
        var entry: [String: Any] = [:]
        if let existing = projects[key] {
            guard let existing = existing as? [String: Any] else { throw .malformed }
            entry = existing
        }
        entry["hasTrustDialogAccepted"] = true
        projects[key] = entry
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

    /// A sibling temporary file renamed over the original, so a reader sees
    /// the old file or the new one and never a partial write. The original's
    /// symlink was resolved by the caller, so the rename replaces its target.
    private static func replace(_ file: URL, with data: Data) throws(GrantError) {
        let manager = FileManager.default
        let temporary = file.deletingLastPathComponent()
            .appendingPathComponent(".\(file.lastPathComponent).plume-\(UUID().uuidString)")
        let permissions = (try? manager.attributesOfItem(atPath: file.path)[.posixPermissions]) ?? 0o600
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: permissions]) else {
            throw .writeFailed("couldn't create a temporary file beside it")
        }
        guard rename(temporary.path, file.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? manager.removeItem(at: temporary)
            throw .writeFailed(reason)
        }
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
