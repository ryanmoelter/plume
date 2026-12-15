import Foundation
import Testing
@testable import Plume

/// Which artifact an Artifact tool row links to: the published page for a
/// publish, the named one for anything else, and none for a listing.
struct ArtifactToolCallTests {
    private let published = "https://claude.ai/code/artifact/0b6f9a1e-2f4c-4d1a-9c55-3e8a7d2b1f00"
    private let existing = "https://claude.ai/artifact/3f2a9c"

    @Test func onlyArtifactToolsAreRecognized() {
        #expect(ArtifactToolCall(name: "Read", input: [:]) == nil)
        #expect(ArtifactToolCall(name: "ArtifactComments", input: [:]) != nil)
    }

    @Test func aPublishLinksToThePageItsResultNames() {
        let call = ArtifactToolCall(name: "Artifact", input: ["file_path": .string("notes.html")])
        #expect(call?.action == "publish")
        #expect(call?.url(result: nil) == nil)
        #expect(call?.url(result: "Published \(published) (private).")?.absoluteString == published)
    }

    @Test(arguments: [
        "mcp__claude-artifacts__publish_files",
        "mcp__claude-artifacts__publish_version",
        "mcp__claude-artifacts__edit_version",
    ])
    func theArtifactsMCPServerPublishToolsLinkToThePageTheirResultNames(tool: String) {
        let call = ArtifactToolCall(name: tool, input: ["title": .string("Plan")])
        #expect(call?.title == "Plan")
        #expect(call?.url(result: "{\"url\": \"https://claude.ai/artifact/LSSYPYNaxbKoVpaBuVXrpM\"}")?.absoluteString
            == "https://claude.ai/artifact/LSSYPYNaxbKoVpaBuVXrpM")
    }

    @Test func theArtifactsMCPServersOtherToolsAreNotPublishes() {
        #expect(ArtifactToolCall(name: "mcp__claude-artifacts__list_artifacts", input: [:]) == nil)
        #expect(ArtifactToolCall(name: "mcp__claude-artifacts__guide", input: [:]) == nil)
    }

    @Test func aPublishVersionTakesItsTitleFromTheHTMLContent() {
        let call = ArtifactToolCall(name: "mcp__claude-artifacts__publish_version", input: [
            "content": .string("<html><head><title>Roadmap</title></head></html>"),
        ])
        #expect(call?.title == "Roadmap")
    }

    @Test func anMCPPublishPrefersItsInputTitleOverTheHTMLs() {
        let call = ArtifactToolCall(name: "mcp__claude-artifacts__publish_version", input: [
            "title": .string("Input title"),
            "content": .string("<title>HTML title</title>"),
        ])
        #expect(call?.title == "Input title")
    }

    @Test func publishFilesReadsTheTitleOfItsIndexHTMLAfterTheInputTitle() {
        let files: JSONValue = .array([
            .object(["as": .string("app.js"), "path": .string("/tmp/app.js")]),
            .object(["as": .string("index.html"), "path": .string("/tmp/index.html")]),
        ])
        let name = "mcp__claude-artifacts__publish_files"
        let read: (String) -> String? = { $0 == "/tmp/index.html" ? "Disk title" : nil }
        #expect(ArtifactToolCall(name: name, input: ["files": files], readsPageTitle: read)?.title == "Disk title")
        #expect(ArtifactToolCall(name: name, input: ["files": files, "title": .string("Input")], readsPageTitle: read)?.title == "Input")
    }

    @Test func aPluginPrefixedArtifactsServerStillMatches() {
        #expect(ArtifactToolCall(name: "mcp__plugin_foo_claude-artifacts__publish_files", input: [:]) != nil)
        #expect(ArtifactToolCall(name: "mcp__plugin_foo_claude-artifacts__list_artifacts", input: [:]) == nil)
        #expect(ArtifactToolCall(name: "mcp__other__publish_files", input: [:]) == nil)
    }

    @Test func aRepublishFallsBackToTheInputURLWhenTheResultNamesNone() {
        let call = ArtifactToolCall(name: "Artifact", input: ["url": .string(existing)])
        #expect(call?.url(result: "Publish refused: conflict")?.absoluteString == existing)
    }

    @Test func aReadLinksToTheArtifactItNamedOverOnesItsResultMentions() {
        let call = ArtifactToolCall(name: "Artifact", input: ["action": .string("read"), "url": .string(existing)])
        #expect(call?.url(result: "Embeds \(published)")?.absoluteString == existing)
    }

    @Test(arguments: ["list", "quickstart", "delete"])
    func actionsWithoutOneLiveArtifactHaveNoLink(action: String) {
        let call = ArtifactToolCall(name: "Artifact", input: ["action": .string(action), "url": .string(existing)])
        #expect(call?.url(result: published) == nil)
    }

    @Test func aPublishTakesThePagesOwnTitleOverTheInputs() {
        let call = ArtifactToolCall(
            name: "Artifact",
            input: ["file_path": .string("/tmp/notes.html"), "title": .string("Fallback")],
            readsPageTitle: { _ in "Release notes" }
        )
        #expect(call?.title == "Release notes")
    }

    @Test func aPageWithoutATitleFallsBackToTheInput() {
        let call = ArtifactToolCall(
            name: "Artifact",
            input: ["file_path": .string("/tmp/notes.html"), "title": .string("Fallback")],
            readsPageTitle: { _ in nil }
        )
        #expect(call?.title == "Fallback")
    }

    @Test func onlyAPublishReadsThePage() {
        let call = ArtifactToolCall(
            name: "Artifact",
            input: ["action": .string("read"), "file_path": .string("/tmp/notes.html")],
            readsPageTitle: { _ in "Should not be read" }
        )
        #expect(call?.title == nil)
    }

    @Test func thePageTitleIsReadFromTheHeadAndCollapsesWhitespace() {
        let html = "<!doctype html><html><head><TITLE lang=\"en\">\n  Release\n  notes </TITLE></head></html>"
        #expect(ArtifactToolCall.pageTitle(inHTML: html) == "Release notes")
        #expect(ArtifactToolCall.pageTitle(inHTML: "<title>   </title>") == nil)
        #expect(ArtifactToolCall.pageTitle(inHTML: "<p>no title</p>") == nil)
    }

    @Test func thePageTitleIsReadFromAFileOnDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).html")
        try "<html><head><title>On disk</title></head></html>".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(ArtifactToolCall.pageTitle(atPath: url.path) == "On disk")
        #expect(ArtifactToolCall.pageTitle(atPath: url.deletingPathExtension().appendingPathExtension("md").path) == nil)
    }

    @Test func onlyClaudeHostsCountAsArtifactLinks() {
        #expect(ArtifactToolCall.artifactURL(in: "see https://evil.example/artifact/abc") == nil)
        #expect(ArtifactToolCall.artifactURL(in: "see https://claude.ai.evil.example/artifact/abc") == nil)
        #expect(ArtifactToolCall.artifactURL(in: "at \(existing).")?.absoluteString == existing)
    }
}

/// The info pane's list: each linked artifact once, in first-touched order,
/// carrying the latest title any call gave it.
struct ConversationArtifactTests {
    private func message(_ calls: ToolCall...) -> ChatMessage {
        ChatMessage(id: UUID().uuidString, role: .assistant, blocks: calls.map { .toolCall($0) }, timestamp: nil)
    }

    private func artifactCall(_ input: [String: JSONValue], result: String?, title: String? = nil) -> ToolCall {
        ToolCall(
            id: UUID().uuidString,
            name: "Artifact",
            summary: ToolCallSummary(name: "Artifact"),
            input: .json("{}"),
            result: result,
            artifact: ArtifactToolCall(name: "Artifact", input: input, readsPageTitle: { _ in title })
        )
    }

    @Test func listsEachArtifactOnceWithItsLatestTitle() {
        let first = "https://claude.ai/code/artifact/aaa"
        let second = "https://claude.ai/code/artifact/bbb"
        let messages = [
            message(artifactCall(["file_path": .string("/tmp/a.html")], result: "Published \(first)", title: "Draft")),
            message(
                artifactCall(["file_path": .string("/tmp/b.html")], result: "Published \(second)", title: "Other"),
                artifactCall(["file_path": .string("/tmp/a.html"), "url": .string(first)], result: "Published \(first)", title: "Final")
            ),
        ]
        let artifacts = ConversationArtifact.artifacts(in: messages)
        #expect(artifacts.map(\.url.absoluteString) == [first, second])
        #expect(artifacts.map(\.title) == ["Final", "Other"])
    }

    @Test func anMCPPublishAppearsInTheConversationsArtifacts() {
        let url = "https://claude.ai/artifact/LSSYPYNaxbKoVpaBuVXrpM"
        let name = "mcp__claude-artifacts__publish_files"
        let publish = ToolCall(
            id: "t1",
            name: name,
            summary: ToolCallSummary(name: name),
            input: .json("{}"),
            result: "Published \(url)",
            artifact: ArtifactToolCall(name: name, input: ["title": .string("Plan")])
        )
        let artifacts = ConversationArtifact.artifacts(in: [message(publish)])
        #expect(artifacts.map(\.url.absoluteString) == [url])
        #expect(artifacts.map(\.title) == ["Plan"])
    }

    @Test func aCallWithoutALinkIsLeftOut() {
        let messages = [
            message(artifactCall(["action": .string("list")], result: "https://claude.ai/code/artifact/aaa")),
            message(artifactCall(["file_path": .string("/tmp/a.html")], result: nil)),
        ]
        #expect(ConversationArtifact.artifacts(in: messages).isEmpty)
    }
}

/// Artifact chips take the latest title the tab's own calls gave each
/// artifact, and fall back to the author's label or the URL for one they never named.
struct ArtifactChipTitlesTests {
    private func call(_ input: [String: JSONValue], result: String?, title: String?) -> ChatMessage {
        let call = ToolCall(
            id: UUID().uuidString,
            name: "Artifact",
            summary: ToolCallSummary(name: "Artifact"),
            input: .json("{}"),
            result: result,
            artifact: ArtifactToolCall(name: "Artifact", input: input, readsPageTitle: { _ in title })
        )
        return ChatMessage(id: UUID().uuidString, role: .assistant, blocks: [.toolCall(call)], timestamp: nil)
    }

    @Test func aRepublishRenamesTheChip() {
        let url = "https://claude.ai/code/artifact/aaa"
        let titles = ArtifactChipTitles(messages: [
            call(["file_path": .string("/tmp/a.html")], result: "Published \(url)", title: "Draft"),
            call(["file_path": .string("/tmp/a.html"), "url": .string(url)], result: "Published \(url)", title: "Final"),
        ])
        #expect(titles.title(forArtifact: "aaa") == "Final")
    }

    @Test func anArtifactNoCallNamedFallsBackToItsLabelThenItsURL() {
        let titles = ArtifactChipTitles(messages: [
            call(["file_path": .string("/tmp/a.html")], result: "Published https://claude.ai/artifact/aaa", title: nil),
        ])
        let url = "https://claude.ai/artifact/zzz"
        #expect(titles.title(forArtifact: "aaa") == nil)
        #expect(titles.title(forArtifact: "zzz", label: "old deck", destination: url) == "old deck")
        #expect(titles.title(forArtifact: "zzz", label: "  ", destination: url) == "claude.ai/artifact/zzz")
        #expect(titles.title(forArtifact: "zzz", label: nil, destination: url) == "claude.ai/artifact/zzz")
    }

    @Test func anMCPPublishTitlesItsChip() {
        let url = "https://claude.ai/artifact/LSSYPYNaxbKoVpaBuVXrpM"
        let name = "mcp__claude-artifacts__publish_files"
        let publish = ToolCall(
            id: "t1",
            name: name,
            summary: ToolCallSummary(name: name),
            input: .json("{}"),
            result: "Published \(url)",
            artifact: ArtifactToolCall(name: name, input: ["title": .string("Turn recovery review")])
        )
        let message = ChatMessage(id: "m1", role: .assistant, blocks: [.toolCall(publish)], timestamp: nil)
        #expect(ArtifactChipTitles(messages: [message]).title(forArtifact: "LSSYPYNaxbKoVpaBuVXrpM") == "Turn recovery review")
    }
}
