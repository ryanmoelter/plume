import Darwin
import Foundation

/// A bare repository, recognized by its contents rather than its name, with
/// no git call.
///
/// Its project root is the folder holding it only when that folder says so:
/// the repository is named `.bare`, or the folder's `.git` file names it.
/// Any other bare repository is its own project root, so its identity never
/// depends on where its worktrees happen to be. Either way new worktrees go
/// beside it, never inside it.
nonisolated enum BareRepository {
    static func isBare(_ path: String) -> Bool {
        guard exists(path, "HEAD", directory: false),
              exists(path, "objects", directory: true),
              exists(path, "refs", directory: true),
              let config = try? String(contentsOfFile: (path as NSString).appendingPathComponent("config"), encoding: .utf8)
        else { return false }
        return configDeclaresBare(config)
    }

    /// `isBare`, or named `.bare`, which has always meant the bare layout
    /// whatever its contents.
    static func isBareLayout(_ path: String) -> Bool {
        (path as NSString).lastPathComponent == ".bare" || isBare(path)
    }

    /// The project root for `repository`, assumed bare.
    static func projectRoot(of repository: String) -> String {
        let parent = (repository as NSString).deletingLastPathComponent
        if (repository as NSString).lastPathComponent == ".bare" { return parent }
        if let target = gitFileTarget(in: parent), samePath(target, repository) { return parent }
        return repository
    }

    /// The bare repository a container folder stands for, or nil when the
    /// folder is a checkout or no container. A checkout's own `.git`
    /// directory wins over any bare repository inside it.
    static func repository(inContainer folder: String) -> String? {
        let dotGit = (folder as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) {
            if isDirectory.boolValue { return nil }
            if let target = gitFileTarget(in: folder), isBare(target) { return target }
        }
        let bare = (folder as NSString).appendingPathComponent(".bare")
        return FileManager.default.fileExists(atPath: bare, isDirectory: &isDirectory) && isDirectory.boolValue ? bare : nil
    }

    /// Where `wt` and the app put a bare repository's new worktrees.
    static func worktreesFolder(of repository: String) -> String {
        (repository as NSString).deletingLastPathComponent
    }

    /// Whether `[core]` sets `bare` to true. The last setting wins, as in git.
    static func configDeclaresBare(_ config: String) -> Bool {
        var inCore = false
        var bare = false
        for rawLine in config.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                let header = line.dropFirst().prefix { $0 != "]" }.trimmingCharacters(in: .whitespaces)
                inCore = header.lowercased() == "core"
                continue
            }
            guard inCore else { continue }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.first?.lowercased() == "bare" else { continue }
            // A key with no `=` is git's shorthand for true.
            bare = parts.count == 1 || isTrue(parts[1])
        }
        return bare
    }

    private static func isTrue(_ rawValue: String) -> Bool {
        var value = rawValue
        if let comment = value.firstIndex(where: { $0 == "#" || $0 == ";" }) {
            value = String(value[..<comment]).trimmingCharacters(in: .whitespaces)
        }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return ["true", "yes", "on", "1"].contains(value.lowercased())
    }

    /// The directory `folder/.git` names when it is a file, a relative
    /// `gitdir:` resolved against `folder`.
    private static func gitFileTarget(in folder: String) -> String? {
        let file = (folder as NSString).appendingPathComponent(".git")
        guard let contents = try? String(contentsOfFile: file, encoding: .utf8),
              let line = contents.split(whereSeparator: \.isNewline).first,
              line.hasPrefix("gitdir:")
        else { return nil }
        var target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return nil }
        if target.hasPrefix("/") { return target }
        // Not `standardizingPath`, which drops `/private` from a path git
        // reports with it.
        while target.hasPrefix("./") { target.removeFirst(2) }
        return (folder as NSString).appendingPathComponent(target)
    }

    /// Compared through `realpath`, since git reports `/private/var` where a
    /// caller may hold `/var`.
    private static func samePath(_ one: String, _ other: String) -> Bool {
        resolved(one) == resolved(other)
    }

    private static func resolved(_ path: String) -> String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    private static func exists(_ path: String, _ name: String, directory: Bool) -> Bool {
        var isDirectory: ObjCBool = false
        let found = FileManager.default.fileExists(
            atPath: (path as NSString).appendingPathComponent(name), isDirectory: &isDirectory
        )
        return found && isDirectory.boolValue == directory
    }
}
