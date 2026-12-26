import Foundation

/// The folder the open palette searches: the tab's folder, one level up for
/// each `../` that starts the query. It never climbs above the home folder
/// when it starts inside it, since nothing above home is anyone's notes, and
/// otherwise stops at `/`.
nonisolated struct MarkdownOpenScope: Equatable, Sendable {
    let root: String
    /// The query after its leading `../` run: what to search for.
    let text: String
    /// One `../` per level actually climbed, so a create row reads relative
    /// to the tab's folder.
    let prefix: String

    init(query: String, directory: String, homeDirectory: String = NSHomeDirectory()) {
        var rest = Substring(query.drop(while: \.isWhitespace))
        var levels = 0
        while rest.hasPrefix("../") {
            levels += 1
            rest = rest.dropFirst(3)
        }
        let start = FileMentionIndex.standardizedPath(directory)
        let home = FileMentionIndex.standardizedPath(homeDirectory)
        let top = start == home || start.hasPrefix(home + "/") ? home : "/"
        var root = start
        var climbed = 0
        while climbed < levels, root != top {
            root = (root as NSString).deletingLastPathComponent
            climbed += 1
        }
        self.root = root
        text = levels == 0 ? query : String(rest)
        prefix = String(repeating: "../", count: climbed)
    }
}

/// What the open palette finds and creates, relative to a scope's root.
nonisolated enum MarkdownOpenSearch {
    static let resultLimit = 30
    /// Above this many files of one kind an empty query lists that kind by
    /// path, last, instead of stating each one for its modification date.
    static let recencyStatLimit = 5_000

    static func openableFiles(in entries: [MentionCandidate.FileEntry]) -> [MentionCandidate.FileEntry] {
        entries.filter { !$0.isDirectory && FileTabContent(path: $0.path) != nil }
    }

    /// Most recently modified first.
    static func byRecency(_ files: [MentionCandidate.FileEntry], root: String, statLimit: Int = recencyStatLimit) -> [MentionCandidate.FileEntry] {
        let kinds = Dictionary(grouping: files) { FileTabContent(path: $0.path) }
        let isDated = { (file: MentionCandidate.FileEntry) in kinds[FileTabContent(path: file.path), default: []].count <= statLimit }
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)
        let dated = files.filter(isDated).map { file in
            let date = try? rootURL.appending(path: file.path).resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            return (file, date ?? .distantPast)
        }
        return dated.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.path < $1.0.path }.map(\.0)
            + files.filter { !isDated($0) }
    }

    /// The image or video `query` names exactly, when it is on disk and
    /// `listed` lacks it, as a build folder git ignores does. Relative to
    /// `root`, under the rules a new file's path follows. Touches the disk.
    static func unlistedMedia(_ query: String, listed: Set<String>, root: String) -> String? {
        guard let content = FileTabContent(path: query.trimmingCharacters(in: .whitespaces)), content != .markdown,
              case .success(let path) = MarkdownNewFilePath.relativePath(query),
              !listed.contains(where: { $0.caseInsensitiveCompare(path) == .orderedSame }),
              FileTabContent.isRegularFile(path: (root as NSString).appendingPathComponent(path))
        else { return nil }
        return path
    }

    static func matches(
        _ query: String,
        in files: [FileMentionMatcher.Prepared],
        limit: Int = resultLimit
    ) -> [String] {
        FileMentionMatcher.matches(query, in: files, limit: limit, looseMatch: .acrossPath).compactMap {
            if case .file(let entry) = $0.candidate { entry.path } else { nil }
        }
    }

    /// The offsets of `name`'s characters that the last `/`-separated part
    /// of `query` matches, first occurrence each, in order; empty when it
    /// doesn't match as a whole.
    static func highlightedOffsets(in name: String, for query: String) -> [Int] {
        let typed = query.split(separator: "/").last.map { Array($0.lowercased()) } ?? []
        guard !typed.isEmpty else { return [] }
        var offsets: [Int] = []
        var next = 0
        for (offset, character) in name.lowercased().enumerated() where next < typed.count && character == typed[next] {
            offsets.append(offset)
            next += 1
        }
        return next == typed.count ? offsets : []
    }

    /// Results first, then the row that creates the query's file, unless
    /// that file already exists or the query names an image or a video, which
    /// can't be created. `scopePrefix` leads the create row's path.
    static func rows(results: [String], query: String, existing: Set<String>, scopePrefix: String = "") -> [MarkdownOpenRow] {
        var rows = results.map(MarkdownOpenRow.file)
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return rows }
        if let content = FileTabContent(path: trimmed), content != .markdown { return rows }
        switch MarkdownNewFilePath.resolve(trimmed) {
        case .success(let path):
            let lowered = Set(existing.map { $0.lowercased() })
            if !lowered.contains(path.lowercased()) { rows.append(.create(scopePrefix + path)) }
        case .failure(let problem):
            rows.append(.cannotCreate(problem))
        }
        return rows
    }
}

nonisolated enum MarkdownOpenRow: Hashable, Identifiable, Sendable {
    case file(String)
    case create(String)
    case cannotCreate(MarkdownNewFilePath.Problem)

    var isFile: Bool {
        if case .file = self { true } else { false }
    }

    var id: String {
        switch self {
        case .file(let path): "file:\(path)"
        case .create(let path): "create:\(path)"
        case .cannotCreate(let problem): "cannot:\(problem)"
        }
    }
}

/// A typed name turned into the relative path of a new markdown file.
nonisolated enum MarkdownNewFilePath {
    enum Problem: Error, Hashable, Sendable {
        case absolute
        case leavesProject
        case noName
        case invalidCharacter

        var message: String {
            switch self {
            case .absolute: "Use a path inside the project, not an absolute one."
            case .leavesProject: "Put “../” only at the start, to search a parent folder."
            case .noName: "Type a file name after the last “/”."
            case .invalidCharacter: "File names can't contain “:”."
            }
        }
    }

    /// `notes` becomes `notes.md` and `docs/plan` becomes `docs/plan.md`;
    /// a name that already has a markdown extension keeps it.
    static func resolve(_ query: String) -> Result<String, Problem> {
        relativePath(query).map { path in
            let name = (path as NSString).lastPathComponent
            return MarkdownFileKind.isMarkdown(path: name) && !name.hasPrefix(".") ? path : path + ".md"
        }
    }

    /// `query` as a path inside the searched folder, its extension untouched.
    static func relativePath(_ query: String) -> Result<String, Problem> {
        let text = query.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("/") || text.hasPrefix("~") { return .failure(.absolute) }
        if text.isEmpty || text.hasSuffix("/") { return .failure(.noName) }
        if text.contains(":") || text.contains("\0") { return .failure(.invalidCharacter) }
        let components = text.split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0 != "." }
        if components.contains("..") { return .failure(.leavesProject) }
        guard let name = components.last, !name.isEmpty, !components.contains(where: \.isEmpty) else {
            return .failure(.noName)
        }
        return .success(components.joined(separator: "/"))
    }

    enum CreateError: LocalizedError {
        case isAFolder(String)

        var errorDescription: String? {
            switch self {
            case .isAFolder(let path): "“\(path)” is a folder."
            }
        }
    }

    /// Creates the file empty, with any folders it needs, and returns its
    /// absolute path. A file already there is left as it is. Touches the
    /// disk, so call it off the main actor.
    static func create(_ relativePath: String, in root: String) throws -> String {
        let url = URL(fileURLWithPath: root, isDirectory: true).appending(path: relativePath).standardizedFileURL
        let rootPath = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
        guard url.path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else {
            throw Problem.leavesProject
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try Data().write(to: url, options: .withoutOverwriting)
        } catch {
            guard FileManager.default.fileExists(atPath: url.path) else { throw error }
            guard FileTabContent.isRegularFile(path: url.path) else { throw CreateError.isAFolder(relativePath) }
        }
        return url.path
    }
}

extension MarkdownNewFilePath.Problem: LocalizedError {
    var errorDescription: String? { message }
}
