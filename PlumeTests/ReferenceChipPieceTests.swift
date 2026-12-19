import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Plume

/// The piece cache writes each resolved reference's title into its block's
/// text, so the reveal and selection count what the chip shows, while copy
/// keeps the source as written.
@MainActor
struct ReferenceChipPieceTests {
    private let dimensions = Dimensions(bodySize: 13)
    private let issueURL = "https://linear.app/p/issue/PLUME-1/slug"
    private let chip = String(ReferenceChipText.placeholder)

    private func build(
        _ cache: ChatPieceCache,
        _ text: String,
        revision: Int = 0,
        titles: [ReferenceTarget: String] = [:],
        teamKeys: Set<String> = [],
        linearIssueURLs: [String: URL] = [:]
    ) -> [ChatPiece] {
        cache.pieces(
            for: [ChatMessage(id: "a", role: .assistant, blocks: [.markdown(text)], timestamp: nil, isLive: false)],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: dimensions,
            referenceRevision: revision,
            linkBase: URL(fileURLWithPath: "/repo"),
            teamKeys: teamKeys,
            referenceTitle: { titles[$0] },
            linearIssueURL: { linearIssueURLs[$0] }
        )
    }

    private func paragraphText(_ pieces: [ChatPiece]) -> String? {
        for piece in pieces {
            if case let .markdown(.paragraph(text), _) = piece.content { return text }
        }
        return nil
    }

    @Test func aBareLinkIsLookedUpAndWrittenAsAChip() {
        let diff = "https://linear.review/o/r/pull/3"
        let target = ReferenceTarget.pullRequest(owner: "o", repo: "r", number: 3)
        let cache = ChatPieceCache()
        _ = build(cache, "Review \(diff) please")
        #expect(cache.referenceTargets == [target])
        let text = paragraphText(build(cache, "Review \(diff) please", revision: 1, titles: [target: "Add chips"]))
        #expect(text == "Review [\(chip)Add chips](\(diff)) please")
    }

    @Test func anUnresolvedReferenceLeavesThePiecesAsTheyWere() {
        let text = "See [PLUME-1](\(issueURL))."
        let plain = ChatPieceCache().pieces(
            for: [ChatMessage(id: "a", role: .assistant, blocks: [.markdown(text)], timestamp: nil, isLive: false)],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: dimensions
        )
        let cache = ChatPieceCache()
        #expect(build(cache, text) == plain)
        #expect(cache.referenceTargets == [.linear(identifier: "PLUME-1")])
    }

    @Test func aLinkAfterAFencedBlockIsNotReadAsInlineCode() {
        let cache = ChatPieceCache()
        let pieces = build(
            cache,
            "```\nlet x = 1\n```\n\nSee [PLUME-1](\(issueURL)) and `x`.",
            titles: [.linear(identifier: "PLUME-1"): "Add chips"]
        )
        #expect(cache.referenceTargets == [.linear(identifier: "PLUME-1")])
        #expect(paragraphText(pieces) == "See [\(chip)Add chips](\(issueURL)) and `x`.")
    }

    @Test func aBareMentionOutsideTheConnectedTeamsStaysPlainEvenBesideAChip() {
        let cache = ChatPieceCache()
        // The title store never evicts a resolved title, so a stale one can
        // sit in `titles` for a team that isn't connected any more. The gate
        // belongs on this path too, not only on which targets get "wanted".
        let pieces = build(
            cache,
            "Open [App.swift](Sources/App.swift) and fix PLUME-1 too.",
            titles: [
                .file(path: "/repo/Sources/App.swift"): "App.swift",
                .linear(identifier: "PLUME-1"): "Add chips",
            ],
            linearIssueURLs: ["PLUME-1": URL(string: issueURL)!]
        )
        #expect(paragraphText(pieces) == "Open [\(chip)App.swift](Sources/App.swift) and fix PLUME-1 too.")
    }

    private func artifactMessages(_ text: String, published url: String, title: String) -> [ChatMessage] {
        let call = ToolCall(
            id: "t",
            name: "Artifact",
            summary: ToolCallSummary(name: "Artifact"),
            input: .json("{}"),
            result: "Published \(url)",
            artifact: ArtifactToolCall(name: "Artifact", input: ["file_path": .string("/tmp/a.html")], readsPageTitle: { _ in title })
        )
        return [
            ChatMessage(id: "c", role: .assistant, blocks: [.toolCall(call)], timestamp: nil, isLive: false),
            ChatMessage(id: "a", role: .assistant, blocks: [.markdown(text)], timestamp: nil, isLive: false),
        ]
    }

    @Test func anArtifactLinkTakesTheTitleTheTabsArtifactCallGaveIt() {
        let url = "https://claude.ai/code/artifact/0f2c"
        let pieces = ChatPieceCache().pieces(
            for: artifactMessages("See [the page](\(url)) or \(url).", published: url, title: "Release notes"),
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            dimensions: dimensions
        )
        #expect(paragraphText(pieces) == "See [\(chip)Release notes](\(url)) or [\(chip)Release notes](\(url)).")
    }

    @Test func anUnnamedArtifactLinkShowsItsLabelOrItsURL() {
        let url = "https://claude.ai/artifact/xyz"
        let cache = ChatPieceCache()
        let pieces = build(cache, "See [old deck](\(url)) or \(url).")
        #expect(cache.referenceTargets == [.artifact(id: "xyz")])
        #expect(paragraphText(pieces) == "See [\(chip)old deck](\(url)) or [\(chip)claude.ai/artifact/xyz](\(url)).")
    }

    @Test func aLongBareArtifactURLIsKeptWhole() {
        let url = "https://claude.ai/code/artifact/0f2c1d9e-8a7b-4c3d-9e1f-123456789abc"
        let pieces = build(ChatPieceCache(), url)
        #expect(paragraphText(pieces) == "[\(chip)claude.ai/code/artifact/0f2c1d9e-8a7b-4c3d-9e1f-123456789abc](\(url))")
    }

    @Test func aResolvedReferenceIsRewrittenAndCopiesAsWritten() throws {
        let text = "See [PLUME-1](\(issueURL))."
        let pieces = build(ChatPieceCache(), text, titles: [.linear(identifier: "PLUME-1"): "Add chips"])
        #expect(paragraphText(pieces) == "See [\(chip)Add chips](\(issueURL)).")
        let piece = try #require(pieces.first { if case .markdown = $0.content { true } else { false } })
        #expect(piece.copySource == text)
        #expect(piece.selectableLength == ("See \(chip)Add chips." as NSString).length)
    }

    @Test func aRevisionBumpRewritesWithoutReparsing() {
        let cache = ChatPieceCache()
        let text = "See [PLUME-1](\(issueURL))."
        _ = build(cache, text)
        #expect(cache.parseCount == 1)
        let pieces = build(cache, text, revision: 1, titles: [.linear(identifier: "PLUME-1"): "Add chips"])
        #expect(cache.parseCount == 1)
        #expect(paragraphText(pieces) == "See [\(chip)Add chips](\(issueURL)).")
    }

    @Test func aRelativeFileLinkResolvesAgainstTheBase() {
        let cache = ChatPieceCache()
        let pieces = build(cache, "Open [App.swift](Sources/App.swift#L4).", titles: [.file(path: "/repo/Sources/App.swift"): "App.swift"])
        #expect(paragraphText(pieces) == "Open [\(chip)App.swift](Sources/App.swift#L4).")
    }

    // MARK: - Selection and copy

    private func chipPieces() -> [ChatPiece] {
        build(ChatPieceCache(), "See [PLUME-1](\(issueURL)) now.", titles: [.linear(identifier: "PLUME-1"): "Add chips"])
    }

    @Test func theSelectableTextCountsWhatTheChipShows() throws {
        let piece = try #require(chipPieces().first)
        #expect(ChatSelectableText(piece: piece).length == piece.selectableLength)
    }

    @Test func aWholePieceCopiesItsSource() {
        let pieces = chipPieces()
        let markdown = ChatSelectionSerializer.markdown(of: pieces, selection: ChatSelectionFixtures.everything(pieces))
        #expect(markdown == "See [PLUME-1](\(issueURL)) now.")
    }

    @Test func partOfAChipCopiesTheWholeReference() throws {
        let pieces = chipPieces()
        let piece = try #require(pieces.first)
        let selection = ChatSelectionFixtures.selection(piece, ChatSelectionFixtures.range(of: "ps now", in: piece))
        #expect(ChatSelectionSerializer.markdown(of: pieces, selection: selection) == "[PLUME-1](\(issueURL)) now")
        #expect(ChatSelectionSerializer.plainText(of: pieces, selection: selection) == "Add chips now")
    }

    @Test func plainTextAndRTFCarryTheTitle() throws {
        let pieces = chipPieces()
        let everything = ChatSelectionFixtures.everything(pieces)
        #expect(ChatSelectionSerializer.plainText(of: pieces, selection: everything) == "See Add chips now.")
        let rtf = try #require(ChatSelectionSerializer.rtf(of: pieces, selection: everything))
        let attributed = try #require(NSAttributedString(rtf: rtf, documentAttributes: nil))
        #expect(attributed.string == "See Add chips now.")
        let link = attributed.attribute(.link, at: 5, effectiveRange: nil)
        #expect((link as? URL)?.absoluteString == issueURL || (link as? String) == issueURL)
    }

    // MARK: - Measurement

    @Test func aLongTitleMeasuresTallerThanItsCanonicalLabel() throws {
        let long = String(repeating: "Wrap ", count: 8)
        let titled = build(ChatPieceCache(), "[#12](https://github.com/o/r/pull/12)", titles: [.pullRequest(owner: "o", repo: "r", number: 12): long])
        let plain = build(ChatPieceCache(), "[#12](https://github.com/o/r/pull/12)")
        func height(_ pieces: [ChatPiece]) throws -> CGFloat {
            let text = try #require(paragraphText(pieces))
            let controller = NSHostingController(rootView: MarkdownBlockView(block: .paragraph(text)))
            return controller.sizeThatFits(in: CGSize(width: 200, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let titledHeight = try height(titled)
        let plainHeight = try height(plain)
        #expect(titledHeight > plainHeight)
    }
}
