import Foundation

/// Resolves the transcript file for an agent session.
///
/// This only locates files and reports activity; `TranscriptParser` parses
/// message content into render-ready chat messages.
nonisolated enum SessionJSONLReader {
    static let projectsDirectory = URL.homeDirectory.appending(path: ".claude/projects")

    /// Claude Code encodes a project directory as JavaScript's
    /// `path.replace(/[^a-zA-Z0-9]/g, "-")`: every UTF-16 unit outside ASCII
    /// letters and digits becomes `-`. So `/Users/me/dev` becomes
    /// `-Users-me-dev`, a hidden directory yields a double dash
    /// (`…/Repo/.plume/x` → `…-Repo--plume-x`), and an emoji yields two.
    ///
    /// Past 200 characters the CLI keeps the first 200 and appends a Bun
    /// hash of the path, which this doesn't reproduce; `locateTranscript`
    /// finds those by session ID instead. Prefer the hook payload's
    /// `transcript_path`, which is authoritative; this derivation is the
    /// fallback.
    static func encodedProjectDirectory(for path: String) -> String {
        let units = lexicallyStandardized(path.precomposedStringWithCanonicalMapping).utf16.map { unit -> UInt16 in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: unit
            default: 0x2D
            }
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// Resolves `.`, `..` and repeated or trailing slashes without going
    /// through `URL`, whose `path` decomposes `é` into two UTF-16 units where
    /// the CLI, encoding the precomposed cwd, counts one.
    private static func lexicallyStandardized(_ path: String) -> String {
        guard path.hasPrefix("/") else {
            return URL(fileURLWithPath: path).standardizedFileURL.path.precomposedStringWithCanonicalMapping
        }
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    static func transcriptPath(
        workingDirectory: String,
        sessionID: String,
        inProjectsDirectory projectsDirectory: URL = SessionJSONLReader.projectsDirectory
    ) -> String {
        projectsDirectory
            .appending(path: encodedProjectDirectory(for: workingDirectory))
            .appending(path: "\(sessionID).jsonl")
            .path
    }

    /// The hook payload carries `transcript_path` directly, which is
    /// authoritative; deriving it from the cwd is the fallback.
    static func resolveTranscriptPath(
        hookProvided: String?,
        workingDirectory: String?,
        sessionID: String?
    ) -> String? {
        if let hookProvided, !hookProvided.isEmpty { return hookProvided }
        guard let workingDirectory, let sessionID, !sessionID.isEmpty else { return nil }
        return transcriptPath(workingDirectory: workingDirectory, sessionID: sessionID)
    }

    /// Activity signal for when hooks misfire — a transcript being written
    /// means the agent is doing something.
    static func lastModified(atPath path: String) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attributes[.modificationDate] as? Date
    }

    /// Claude Code writes its own generated session title into the transcript
    /// as `{"type":"ai-title","aiTitle":"…"}`, rewriting it as the
    /// conversation develops, so the last one is the current title. Nil means
    /// Claude has not titled the session yet — short sessions never get one.
    static func latestAITitle(atPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return latestAITitle(in: data)
    }

    static func latestAITitle(in data: Data) -> String? {
        latestTitle(in: data, type: "ai-title", \.aiTitle)
    }

    /// `/rename` appends `{"type":"custom-title","customTitle":"…"}`, and the
    /// CLI repeats the line on later writes, so the last one is current.
    static func latestCustomTitle(in data: Data) -> String? {
        latestTitle(in: data, type: "custom-title", \.customTitle)
    }

    private static func latestTitle(in data: Data, type: String, _ field: KeyPath<TitleEntry, String?>) -> String? {
        let decoder = JSONDecoder()
        // A transcript is mostly line types Plume does not model, so every
        // line that fails to decode is skipped rather than treated as an error.
        let marker = Data(type.utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            // Decoding every line of a long transcript costs seconds; almost
            // none of them can be a title.
            guard line.firstRange(of: marker) != nil,
                  let entry = try? decoder.decode(TitleEntry.self, from: Data(line)),
                  entry.type == type,
                  let title = entry[keyPath: field],
                  !title.isEmpty
            else { continue }
            return title
        }
        return nil
    }

    private struct TitleEntry: Decodable {
        let type: String?
        let aiTitle: String?
        let customTitle: String?
    }

    /// Where the session was launched: the first `cwd` its transcript records.
    /// Later entries follow the agent as it moves, into a subdirectory or an
    /// `EnterWorktree` worktree, so only the first one is the launch position.
    static func launchDirectory(atPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return launchDirectory(in: data)
    }

    static func launchDirectory(in data: Data) -> String? {
        let decoder = JSONDecoder()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let entry = try? decoder.decode(DirectoryEntry.self, from: Data(line)),
                  let cwd = entry.cwd,
                  !cwd.isEmpty
            else { continue }
            return cwd
        }
        return nil
    }

    private struct DirectoryEntry: Decodable {
        let cwd: String?
    }

    /// The worktree an `EnterWorktree` left the session in, when no later
    /// `ExitWorktree` came back out.
    static func activeWorktree(atPath path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        var active: String?
        let markers = [Data("worktreePath".utf8), Data("restoredCwd".utf8)]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard markers.contains(where: { line.range(of: $0) != nil }) else { continue }
            guard let result = (try? decoder.decode(WorktreeEntry.self, from: Data(line)))?.toolUseResult else { continue }
            if result.restoredCwd != nil {
                active = nil
            } else if let worktree = result.worktreePath, !worktree.isEmpty {
                active = worktree
            }
        }
        return active
    }

    static func isInsideActiveWorktree(_ directory: String, transcriptPath: String?) -> Bool {
        guard let transcriptPath, let worktree = activeWorktree(atPath: transcriptPath) else { return false }
        let root = (worktree as NSString).standardizingPath
        let folder = (directory as NSString).standardizingPath
        return folder == root || folder.hasPrefix(root + "/")
    }

    private struct WorktreeEntry: Decodable {
        struct Result: Decodable {
            let worktreePath: String?
            let restoredCwd: String?

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                worktreePath = try? container.decodeIfPresent(String.self, forKey: .worktreePath)
                restoredCwd = try? container.decodeIfPresent(String.self, forKey: .restoredCwd)
            }

            private enum CodingKeys: String, CodingKey { case worktreePath, restoredCwd }
        }

        let toolUseResult: Result?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            toolUseResult = try? container.decodeIfPresent(Result.self, forKey: .toolUseResult)
        }

        private enum CodingKeys: String, CodingKey { case toolUseResult }
    }

    static func exists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    /// Finds `<sessionID>.jsonl` under any project directory.
    ///
    /// A session id is unique across the whole tree, so the directory need
    /// not be known. That is what makes a relocated session findable:
    /// `EnterWorktree` moves a live transcript into a project directory keyed
    /// by the worktree's path while keeping the session id, so the path
    /// derived from the task's original folder stops being written to.
    ///
    /// Empty files are ignored. `FileWatcher` creates the file it watches, so
    /// a moved-away transcript leaves a zero-byte stub behind at the old path
    /// and matching it would defeat the search.
    static func locateTranscript(
        sessionID: String,
        inProjectsDirectory projectsDirectory: URL = SessionJSONLReader.projectsDirectory
    ) -> String? {
        guard !sessionID.isEmpty, !sessionID.contains("/"), !sessionID.hasPrefix(".") else { return nil }
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(atPath: projectsDirectory.path) else { return nil }

        for entry in entries.sorted() {
            let candidate = projectsDirectory
                .appending(path: entry)
                .appending(path: "\(sessionID).jsonl")
                .path
            if hasContent(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Where a session's transcript actually is: the path derived from the
    /// working directory when something has been written there, otherwise
    /// wherever the session has moved to.
    ///
    /// Falls back to the derived path when neither has content, so a session
    /// whose first line is still unwritten keeps waiting on the path Claude
    /// Code is about to create.
    static func resolvedTranscriptPath(
        workingDirectory: String,
        sessionID: String,
        inProjectsDirectory projectsDirectory: URL = SessionJSONLReader.projectsDirectory
    ) -> String {
        let derived = transcriptPath(
            workingDirectory: workingDirectory, sessionID: sessionID, inProjectsDirectory: projectsDirectory
        )
        if hasContent(atPath: derived) { return derived }
        return locateTranscript(sessionID: sessionID, inProjectsDirectory: projectsDirectory) ?? derived
    }

    static func hasContent(atPath path: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int
        else { return false }
        return size > 0
    }

    /// Subagent transcripts live alongside the main one, in a directory
    /// named after it minus the `.jsonl` extension.
    static func subagentsDirectory(forTranscriptPath transcriptPath: String) -> String {
        (transcriptPath as NSString).deletingPathExtension + "/subagents"
    }

    /// The `agent-*.jsonl` transcripts under a session's subagents
    /// directory, sorted, or empty if the directory does not exist.
    static func subagentTranscriptPaths(forTranscriptPath transcriptPath: String) -> [String] {
        listedSubagentTranscriptPaths(forTranscriptPath: transcriptPath) ?? []
    }

    /// Like `subagentTranscriptPaths`, but nil when the directory could not
    /// be listed, so a missing directory is not mistaken for an empty one.
    static func listedSubagentTranscriptPaths(forTranscriptPath transcriptPath: String) -> [String]? {
        let directory = subagentsDirectory(forTranscriptPath: transcriptPath)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        return entries
            .filter { $0.hasPrefix("agent-") && $0.hasSuffix(".jsonl") }
            .sorted()
            .map { directory + "/" + $0 }
    }
}
