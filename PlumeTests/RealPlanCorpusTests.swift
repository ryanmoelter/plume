import Foundation
import Testing

@testable import Plume

/// Parses every plan file in a corpus through `MarkdownBlock`, the same way
/// `RealTranscriptCorpusTests` locks the transcript parser against real files
/// rather than hand-written ones: the anonymized fixture sample everywhere,
/// and this machine's `~/.claude/plans` too where it has any.
struct RealPlanCorpusTests {
    @Test(arguments: ClaudeCorpus.withPlans)
    func everyPlanFileParsesIntoAtLeastOneBlock(in corpus: ClaudeCorpus) throws {
        let files = ClaudeCorpus.files(in: corpus.plansDirectory, withExtension: "md")
        let contents = files.compactMap { url -> (name: String, text: String)? in
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return (url.lastPathComponent, text)
        }
        try #require(!contents.isEmpty, "no non-empty plan files in \(corpus)")

        for (name, text) in contents {
            #expect(!MarkdownBlock.parse(text).isEmpty, "\(name) parsed into no blocks")
        }
    }
}
