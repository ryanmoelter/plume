import Foundation
import Synchronization
import Testing

@testable import Plume

/// Parses every transcript in a corpus of real ones, locking the parser
/// against what Claude Code actually writes. Each test runs on the anonymized
/// fixture sample everywhere, and on this machine's `~/.claude` too where it
/// has transcripts. A Claude Code format change shows up there first, as main
/// transcripts that suddenly yield nothing. A transcript that crashes or hangs
/// the parser takes the whole suite down.
struct RealTranscriptCorpusTests {
    @Test(arguments: ClaudeCorpus.withTranscripts)
    func mainTranscriptsYieldMessages(in corpus: ClaudeCorpus) async throws {
        let main = await ParsedCorpus.of(corpus).main
        try #require(!main.isEmpty, "no transcripts in \(corpus)")

        let withMessages = main.count { $0.hasMessages }

        // A handful of transcripts are metadata-only stubs — a session that
        // opened and never exchanged a message. The rest must parse.
        #expect(
            withMessages > main.count * 3 / 4,
            "only \(withMessages) of \(main.count) main transcripts yielded messages"
        )
    }

    /// Every subagent file is sidechain, which the main parser drops. Reading
    /// one as a main transcript therefore yields nothing — the property that
    /// keeps subagent turns out of the main conversation.
    @Test(arguments: ClaudeCorpus.withTranscripts)
    func subagentTranscriptsAreSkippedAsSidechains(in corpus: ClaudeCorpus) async throws {
        let subagent = await ParsedCorpus.of(corpus).subagent
        try #require(!subagent.isEmpty, "no subagent transcripts in \(corpus)")

        let leaked = subagent.count { $0.hasMessages }
        #expect(leaked == 0, "\(leaked) subagent transcripts leaked into a main parse")
    }

    /// No user message in the real corpus may open with an injected wrapper.
    /// This is the regression guard for the classifier: if Claude Code adds a
    /// new wrapper tag, or renames one, the content starts rendering as the
    /// user's own prose again and this fails.
    @Test(arguments: ClaudeCorpus.withTranscripts)
    func noInjectedContentRendersAsUserProse(in corpus: ClaudeCorpus) async throws {
        let main = await ParsedCorpus.of(corpus).main
        try #require(!main.isEmpty, "no transcripts in \(corpus)")

        let leaked = main.flatMap(\.injectedProse)
        #expect(leaked.isEmpty, "injected content rendered as user prose:\n\(leaked.prefix(5).joined(separator: "\n"))")
    }

    /// Almost every real `ExitPlanMode` and `AskUserQuestion` must decode to
    /// a structured payload. A payload-shape change in Claude Code shows up
    /// as these falling back to raw JSON.
    @Test(arguments: ClaudeCorpus.withTranscripts)
    func interactiveToolCallsDecodeAcrossTheCorpus(in corpus: ClaudeCorpus) async throws {
        let main = await ParsedCorpus.of(corpus).main
        try #require(!main.isEmpty, "no transcripts in \(corpus)")

        let total = main.reduce(0) { $0 + $1.interactiveCalls }
        let decoded = main.reduce(0) { $0 + $1.decodedInteractiveCalls }
        try #require(total > 0, "no interactive tool calls in the corpus")
        // One known ExitPlanMode carries an empty input and correctly falls
        // back, so this is a high bar rather than a total.
        #expect(
            decoded > total * 9 / 10,
            "only \(decoded) of \(total) interactive tool calls decoded"
        )
    }

    /// The resume picker must not degrade into a list of bare UUIDs. A
    /// session whose only user line is a command's own output genuinely has
    /// nothing to be called, so the guard is a proportion rather than a
    /// certainty — a format change shows up as the labelled share collapsing.
    @Test(arguments: ClaudeCorpus.withTranscripts)
    func nearlyEverySessionWithContentHasALabel(in corpus: ClaudeCorpus) async throws {
        let substantial = await ParsedCorpus.of(corpus).main.filter(\.hasMessages)
        try #require(!substantial.isEmpty)

        let unlabelled = substantial.count { file in
            let session = SessionJSONLReader.storedSession(
                atTranscriptPath: file.url.path,
                workingDirectory: file.url.deletingLastPathComponent().path
            )
            guard let session else { return true }
            return session.title == nil && session.firstUserMessage == nil
        }

        // Cross-multiplied rather than `< count / 20`: integer division put the bound on a whole
        // session, so a corpus of 51 rejected 2 unlabelled (3.9%) for tying it.
        #expect(
            unlabelled * 20 <= substantial.count,
            "\(unlabelled) of \(substantial.count) sessions would list as a bare UUID"
        )
    }
}

/// What the tests read from each transcript. A corpus is parsed once, a few
/// files at a time, and only this is kept: whole transcripts would hold
/// gigabytes.
private nonisolated struct ParsedCorpus: Sendable {
    struct File: Sendable {
        let url: URL
        var hasMessages = false
        /// User messages that open with an injected wrapper.
        var injectedProse: [String] = []
        var interactiveCalls = 0
        var decodedInteractiveCalls = 0

        init(_ url: URL) {
            self.url = url
            guard let data = try? Data(contentsOf: url) else { return }
            let messages = TranscriptParser.parse(data).messages
            hasMessages = !messages.isEmpty
            for message in messages {
                for block in message.blocks {
                    switch block {
                    case .markdown(let text) where message.role == .user:
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.hasPrefix("<") || trimmed.hasPrefix("Base directory for this skill:")
                            || trimmed.hasPrefix("[Request interrupted") {
                            injectedProse.append("\(url.lastPathComponent): \(trimmed.prefix(60))")
                        }
                    case .toolCall(let call) where call.name == "ExitPlanMode" || call.name == "AskUserQuestion":
                        interactiveCalls += 1
                        if call.interactive != nil { decodedInteractiveCalls += 1 }
                    default:
                        break
                    }
                }
            }
        }
    }

    /// A main transcript is one directly under a project directory; the
    /// `subagents/agent-*.jsonl` files beside it hold sidechain lines, which
    /// `TranscriptParser` skips by design.
    let main: [File]
    let subagent: [File]

    private static let parses = Mutex<[ClaudeCorpus: Task<ParsedCorpus, Never>]>([:])

    static func of(_ corpus: ClaudeCorpus) async -> ParsedCorpus {
        await parses.withLock { parses in
            if let parse = parses[corpus] { return parse }
            let parse = Task.detached { await parse(corpus) }
            parses[corpus] = parse
            return parse
        }.value
    }

    private static func parse(_ corpus: ClaudeCorpus) async -> ParsedCorpus {
        var urls = ClaudeCorpus.files(in: corpus.projectsDirectory, withExtension: "jsonl").makeIterator()
        let files = await withTaskGroup(of: File.self) { group in
            for _ in 0..<4 {
                if let url = urls.next() { group.addTask { File(url) } }
            }
            var files: [File] = []
            for await file in group {
                files.append(file)
                if let url = urls.next() { group.addTask { File(url) } }
            }
            return files
        }
        func isSubagent(_ file: File) -> Bool { file.url.deletingLastPathComponent().lastPathComponent == "subagents" }
        return ParsedCorpus(main: files.filter { !isSubagent($0) }, subagent: files.filter(isSubagent))
    }
}
