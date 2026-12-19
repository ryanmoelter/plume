#if DEBUG
import CryptoKit
import Foundation

/// The git repository behind the fake GitHub backend, so a fake pull
/// request's Files mode has a real diff to show. Content lives here, and the
/// repository is written with `git fast-import` under a fixed author and
/// fixed dates, so every build gives the same oids.
///
/// The pull request's base is `main`. Its head commits follow, and `pushed`
/// is one more commit the fake moves the head to on "Push New Commits".
nonisolated enum FakeGitHubRepository {
    typealias Tree = [String: String]

    struct CommitSpec: Hashable, Sendable {
        let message: String
        let date: Date
        let tree: Tree
    }

    struct Content: Hashable, Sendable {
        let name: String
        let base: CommitSpec
        /// Oldest first; the last is the pull request's head.
        let commits: [CommitSpec]
        let pushed: CommitSpec

        /// Changes whenever any content does, so a stale build is never reused.
        var fingerprint: String {
            var hasher = SHA256()
            for spec in [base] + commits + [pushed] {
                hasher.update(data: Data(spec.message.utf8))
                hasher.update(data: Data(String(spec.date.timeIntervalSince1970).utf8))
                for path in spec.tree.keys.sorted() {
                    hasher.update(data: Data(path.utf8 + [0]))
                    hasher.update(data: Data(spec.tree[path, default: ""].utf8 + [0]))
                }
            }
            return hasher.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Commit: Hashable, Sendable {
        let oid: String
        let spec: CommitSpec
        var headline: String { spec.message.split(separator: "\n").first.map(String.init) ?? "" }
    }

    struct Stats: Hashable, Sendable {
        let additions: Int
        let deletions: Int
        let changedFiles: Int
    }

    /// A built repository: where it is, its commits and, for every commit
    /// after the base, the hunks of the diff from the base, by path.
    struct Built: Hashable, Sendable {
        let directory: String
        let base: Commit
        let commits: [Commit]
        let pushed: Commit
        let hunks: [String: [String: [DiffHunk]]]

        var head: Commit { commits[commits.count - 1] }

        func commit(_ oid: String) -> Commit? {
            ([base] + commits + [pushed]).first { $0.oid == oid }
        }

        func stats(at oid: String) -> Stats {
            let files = hunks[oid] ?? [:]
            let lines = files.values.flatMap { $0.flatMap(\.lines) }
            return Stats(
                additions: lines.count { $0.kind == .added },
                deletions: lines.count { $0.kind == .removed },
                changedFiles: files.count
            )
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let authorName = "Fake GitHub"
    static let authorEmail = "fake-github@plume.invalid"

    /// The refs each commit is written to; `main` is the base.
    static func ref(forCommit index: Int) -> String { "refs/plume/fake/commit-\(index + 1)" }
    static let pushedRef = "refs/plume/fake/pushed"
    static let baseRef = "refs/heads/main"

    /// Builds `content` under `parent`, or reuses an earlier build of the
    /// same content. Blocks on `git`, so call it off the main actor.
    static func prepare(_ content: Content, under parent: URL) throws -> Built {
        let directory = parent.appending(path: "\(content.name)-\(content.fingerprint)", directoryHint: .isDirectory)
        if let built = try? read(content, at: directory.path) { return built }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appending(path: ".\(content.name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: staging) }
        try write(content, to: staging.path)
        do {
            try FileManager.default.moveItem(at: staging, to: directory)
        } catch {
            // Another build of the same content won the race; it is identical.
            guard FileManager.default.fileExists(atPath: directory.path) else { throw error }
        }
        return try read(content, at: directory.path)
    }

    /// Writes the repository with no reuse, for tests that compare builds.
    static func build(_ content: Content, at directory: String) throws -> Built {
        try write(content, to: directory)
        return try read(content, at: directory)
    }

    // MARK: Writing

    /// Plumbing only, with the user's git config shut out, so neither a
    /// signing setting nor a hook nor a default branch name changes a byte.
    private static let isolatedEnvironment = [
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_TERMINAL_PROMPT": "0",
    ]

    private static func write(_ content: Content, to directory: String) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try GitRunner.run(["init", "--quiet", "--template=", "--initial-branch=main", "--object-format=sha1", directory], environment: isolatedEnvironment)
        var stream = ""
        var mark = 0
        func commit(_ spec: CommitSpec, ref: String, parent: Int?) -> Int {
            mark += 1
            let stamp = "\(Int(spec.date.timeIntervalSince1970)) +0000"
            stream += "commit \(ref)\nmark :\(mark)\n"
            stream += "author \(authorName) <\(authorEmail)> \(stamp)\n"
            stream += "committer \(authorName) <\(authorEmail)> \(stamp)\n"
            stream += data(spec.message + "\n")
            if let parent { stream += "from :\(parent)\n" }
            stream += "deleteall\n"
            for path in spec.tree.keys.sorted() {
                stream += "M 100644 inline \(path)\n" + data(spec.tree[path, default: ""])
            }
            stream += "\n"
            return mark
        }
        var parent = commit(content.base, ref: baseRef, parent: nil)
        for (index, spec) in content.commits.enumerated() {
            parent = commit(spec, ref: ref(forCommit: index), parent: parent)
        }
        _ = commit(content.pushed, ref: pushedRef, parent: parent)
        try GitRunner.run(["fast-import", "--quiet", "--done"], in: directory, environment: isolatedEnvironment, input: Data((stream + "done\n").utf8))
    }

    private static func data(_ text: String) -> String {
        "data \(text.utf8.count)\n\(text)\n"
    }

    // MARK: Reading

    private static func read(_ content: Content, at directory: String) throws -> Built {
        let refs = [baseRef] + content.commits.indices.map(ref(forCommit:)) + [pushedRef]
        let output = try GitRunner.run(["rev-parse"] + refs, in: directory)
        let oids = output.split(separator: "\n").map(String.init)
        guard oids.count == refs.count, try GitRunner.run(["rev-parse", "--show-toplevel"], in: directory) == RepositoryWatchScope.realPath(directory) else {
            throw Failure(message: "\(directory) is not a fake GitHub repository")
        }
        let base = Commit(oid: oids[0], spec: content.base)
        let commits = content.commits.enumerated().map { Commit(oid: oids[$0.offset + 1], spec: $0.element) }
        let pushed = Commit(oid: oids[oids.count - 1], spec: content.pushed)
        var hunks: [String: [String: [DiffHunk]]] = [:]
        for commit in commits + [pushed] {
            hunks[commit.oid] = try fileHunks(from: base.oid, to: commit.oid, in: directory)
        }
        return Built(directory: directory, base: base, commits: commits, pushed: pushed, hunks: hunks)
    }

    /// The same diff the review document reads, under the user's own config,
    /// so the hunks the fake checks against are the hunks on screen. The
    /// content here never holds a line starting `diff --git`, which is what
    /// makes splitting the whole patch at those lines safe.
    static func fileHunks(from base: String, to head: String, in directory: String) throws -> [String: [DiffHunk]] {
        let patch = try GitRunner.run(
            ["-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--no-relative", "-M", base, head, "--"],
            in: directory, trimsOutput: false
        )
        var files: [String: [DiffHunk]] = [:]
        for chunk in ("\n" + patch).components(separatedBy: "\ndiff --git ") where !chunk.isEmpty {
            let lines = chunk.split(separator: "\n", omittingEmptySubsequences: false)
            let renamedTo = lines.first { $0.hasPrefix("rename to ") }.map { String($0.dropFirst("rename to ".count)) }
            let newPath = lines.first { $0.hasPrefix("+++ b/") }.map { String($0.dropFirst("+++ b/".count)) }
            let oldPath = lines.first { $0.hasPrefix("--- a/") }.map { String($0.dropFirst("--- a/".count)) }
            guard let path = renamedTo ?? newPath ?? oldPath else { continue }
            if case .text(let hunks) = GitDiffParser.patch("diff --git " + chunk) { files[path] = hunks } else { files[path] = [] }
        }
        return files
    }
}

// MARK: - Content

nonisolated extension FakeGitHubRepository.Content {
    /// A handful of files in Swift, Python, TypeScript and Markdown: an
    /// added file, a deleted one, a rename, a file with hunks far apart, and
    /// one long added file.
    static let standard = Self.make(name: "greeter", extraFiles: 0)

    /// `standard` plus many small added files.
    static let large = Self.make(name: "greeter-large", extraFiles: 60)

    private enum Stage: Int, Comparable {
        case base, first, second, pushed
        static func < (lhs: Stage, rhs: Stage) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    static let baseDate = Date(timeIntervalSince1970: 1_790_841_600) // 2026-10-01 08:00 UTC

    private static func make(name: String, extraFiles: Int) -> Self {
        func tree(_ stage: Stage) -> FakeGitHubRepository.Tree {
            var files: FakeGitHubRepository.Tree = [
                "README.md": readme(stage),
                "Sources/Greeter/Greeter.swift": greeter(stage),
                "scripts/release.py": release(stage),
            ]
            if stage == .base {
                files["Sources/Greeter/Formatting.swift"] = formatting(stage)
                files["web/legacy.js"] = legacyScript
            } else {
                files["Sources/Greeter/NameFormatting.swift"] = formatting(stage)
                files["Sources/Greeter/Farewell.swift"] = farewell(stage)
                files["Sources/Greeter/Catalog.swift"] = catalog
                files["web/app.ts"] = app(stage)
                for index in 0..<extraFiles {
                    files[String(format: "Sources/Generated/Module%02d.swift", index + 1)] = generatedModule(index + 1)
                }
            }
            return files
        }
        func spec(_ message: String, hours: Double, _ stage: Stage) -> FakeGitHubRepository.CommitSpec {
            .init(message: message, date: baseDate.addingTimeInterval(hours * 3600), tree: tree(stage))
        }
        return Self(
            name: name,
            base: spec("Start the greeter", hours: 0, .base),
            commits: [
                spec("Add farewells and trim names", hours: 26, .first),
                spec("Tidy the release script", hours: 50, .second),
            ],
            pushed: spec("Fall back to a name when it is empty", hours: 74, .pushed)
        )
    }

    private static func readme(_ stage: Stage) -> String {
        var text = """
        # Greeter

        Greets people from the command line.

        ## Usage

            greeter Ada

        """
        if stage >= .first {
            text += """

            Say goodbye with `greeter --farewell Ada`.

            """
        }
        text += """

        ## Development

        Run `swift test` before you push.

        """
        return text
    }

    private static func greeter(_ stage: Stage) -> String {
        var lines = ["import Foundation", "", "/// Greets people by name.", "struct Greeter {"]
        if stage >= .pushed {
            lines += ["    /// Used when a name is empty.", "    var fallbackName = \"friend\""]
        }
        lines += ["    var punctuation = \"!\"", "", "    func greet(_ name: String) -> String {"]
        switch stage {
        case .base:
            lines += ["        \"Hello, \" + name + punctuation"]
        case .first, .second:
            lines += ["        let trimmed = name.trimmingCharacters(in: .whitespaces)", "        return \"Hello, \\(trimmed)\\(punctuation)\""]
        case .pushed:
            lines += [
                "        let trimmed = name.trimmingCharacters(in: .whitespaces)",
                "        let shown = trimmed.isEmpty ? fallbackName : trimmed",
                "        return \"Hello, \\(shown)\\(punctuation)\"",
            ]
        }
        lines += ["    }"]
        for index in 1...40 {
            lines += ["", "    func phrase\(index)() -> String {"]
            if index == 20, stage >= .first {
                lines += ["        let count = \(index)", "        return \"phrase \\(count)\""]
            } else {
                lines += ["        \"phrase \(index)\""]
            }
            lines += ["    }"]
        }
        lines += ["", "    func shout(_ name: String) -> String {"]
        switch stage {
        case .base: lines += ["        greet(name).uppercased()"]
        case .first, .second: lines += ["        greet(name).uppercased() + \"!!\""]
        case .pushed: lines += ["        greet(name).uppercased(with: Locale(identifier: \"en_US_POSIX\")) + \"!!\""]
        }
        lines += ["    }", "}"]
        return lines.joined(separator: "\n") + "\n"
    }

    private static func formatting(_ stage: Stage) -> String {
        let type = stage == .base ? "Formatting" : "NameFormatting"
        return """
        import Foundation

        /// Formats a person's name for a greeting.
        enum \(type) {
            static func display(_ first: String, _ last: String) -> String {
                [first, last].filter { !$0.isEmpty }.joined(separator: " ")
            }

            static func initials(_ first: String, _ last: String) -> String {
                [first, last].compactMap(\\.first).map(String.init).joined()
            }

            static func sorted(_ names: [String]) -> [String] {
                names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }
        }

        """
    }

    private static func farewell(_ stage: Stage) -> String {
        var text = """
        import Foundation

        /// Says goodbye, the way `Greeter` says hello.
        struct Farewell {
            var greeter = Greeter()

            func bid(_ name: String) -> String {
                "Goodbye, \\(name)."
            }

        """
        if stage >= .pushed {
            text += """

                func bidAll(_ names: [String]) -> [String] {
                    names.map(bid)
                }

            """
        }
        return text + "}\n"
    }

    private static func release(_ stage: Stage) -> String {
        let bump: String = switch stage {
        case .base: "    return version + 1"
        case .first: "    return int(version) + 1"
        case .second, .pushed: "    return int(version.strip()) + 1"
        }
        return """
        #!/usr/bin/env python3
        \"\"\"Cuts a release of the greeter.\"\"\"

        import subprocess
        import sys


        def current_version():
            with open("VERSION") as handle:
                return handle.read()


        def bump(version):
        \(bump)


        def tag(version):
            subprocess.run(["git", "tag", f"v{version}"], check=True)


        def main():
            version = bump(current_version())
            tag(version)
            print(f"Tagged v{version}")
            return 0


        if __name__ == "__main__":
            sys.exit(main())

        """
    }

    private static func app(_ stage: Stage) -> String {
        let greeting = stage >= .second ? "`Hello, ${name.trim()}!`" : "`Hello, ${name}!`"
        return """
        type Person = { name: string };

        export function greet({ name }: Person): string {
          return \(greeting);
        }

        export function greetAll(people: Person[]): string[] {
          return people.map(greet);
        }

        """
    }

    private static let legacyScript = """
    // The greeting the old web page used, before web/app.ts.
    function greet(name) {
      return "Hello, " + name + "!";
    }

    function greetAll(names) {
      var greetings = [];
      for (var i = 0; i < names.length; i++) {
        greetings.push(greet(names[i]));
      }
      return greetings;
    }

    module.exports = { greet: greet, greetAll: greetAll };

    """

    /// A long added file, for scrolling and for a file count that dwarfs the rest.
    private static let catalog: String = {
        let words = ["hello", "hi", "hey", "greetings", "welcome", "howdy", "good day", "salutations"]
        var lines = ["/// Every greeting the catalog knows, in a fixed order.", "enum Catalog {", "    static let greetings: [String] = ["]
        for index in 0..<1_200 {
            lines.append("        \"\(words[index % words.count]) #\(index + 1)\",")
        }
        lines += ["    ]", "}"]
        return lines.joined(separator: "\n") + "\n"
    }()

    private static func generatedModule(_ index: Int) -> String {
        """
        /// Generated module \(index).
        enum Module\(index) {
            static let name = "module-\(index)"
            static let weight = \(index * 7 % 13)
        }

        """
    }
}
#endif
