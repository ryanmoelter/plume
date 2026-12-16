import Foundation
import SwiftData
import Testing

@testable import Plume

/// A web tab opened beside the chat lands in the other pane, splitting an
/// unsplit task, and takes focus unless an agent asked for it; opening the
/// same artifact again selects the tab already showing it.
@MainActor
struct WebTabTests {
    private let context: ModelContext
    private let artifact = URL(string: "https://claude.ai/artifact/abc-123")!

    init() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
    }

    @Test func aTabHasNoURLByDefaultAndIsNamedForItsHost() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.addTab(to: task, kind: .web, in: context)
        #expect(tab.kindRaw == "web")
        #expect(tab.webURL == nil)
        #expect(tab.displayTitle == "Web")
        tab.webURL = artifact.absoluteString
        #expect(tab.displayTitle == "claude.ai")
        tab.title = "My Artifact"
        #expect(tab.displayTitle == "My Artifact")
    }

    @Test func openingBesideAnUnsplitChatSplitsRightAndFocusesTheNewPane() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)

        let web = TaskStore.openWebTab(url: artifact, in: task, context: context)

        #expect(task.paneCount == 2)
        #expect(chat.paneIndex == 0)
        #expect(web.paneIndex == 1)
        #expect(web.webURL == artifact.absoluteString)
        #expect(task.selectedTabID == web.id)
        #expect(task.focusedPane == 1)
    }

    @Test func openingBesideASplitChatUsesTheOtherPane() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        let terminal = TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.openInSplit(terminal, side: .left, in: task)
        TaskStore.selectTab(chat, in: task)
        #expect(chat.paneIndex == 1)

        let web = TaskStore.openWebTab(url: artifact, in: task, context: context)

        #expect(task.paneCount == 2)
        #expect(web.paneIndex == 0)
        #expect(task.selectedTabID == web.id)
        #expect(task.paneTabIDs.contains(chat.id))
    }

    @Test func anAgentsRequestLeavesFocusWhereItWas() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)

        let web = TaskStore.openWebTab(url: artifact, besideTab: chat.id, focusing: false, in: task, context: context)

        #expect(web.paneIndex == 1)
        #expect(task.selectedTabID == chat.id)
        #expect(task.paneTabIDs.contains(web.id))
    }

    @Test func openingTheSameArtifactAgainSelectsTheOneTab() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        let first = TaskStore.openWebTab(url: artifact, in: task, context: context)
        TaskStore.selectTab(chat, in: task)

        let second = TaskStore.openWebTab(
            url: URL(string: "https://www.claude.ai/code/artifact/abc-123?x=1")!, in: task, context: context
        )

        #expect(second.id == first.id)
        #expect(task.tabs.filter { $0.kind == .web }.count == 1)
        #expect(task.selectedTabID == first.id)
    }

    @Test func aURLDifferingOnlyInSpellingSelectsTheOneTab() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = TaskStore.openWebTab(url: URL(string: "https://Example.com")!, in: task, context: context)

        let second = TaskStore.openWebTab(url: URL(string: "https://example.com/")!, in: task, context: context)

        #expect(second.id == first.id)
    }

    @Test func anotherPageOpensAnotherTab() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = TaskStore.openWebTab(url: artifact, in: task, context: context)

        let second = TaskStore.openWebTab(url: URL(string: "https://claude.ai/artifact/other")!, in: task, context: context)

        #expect(second.id != first.id)
        #expect(task.tabs.filter { $0.kind == .web }.count == 2)
    }

    @Test(arguments: [
        ("claude.ai", "https://claude.ai"),
        ("  claude.ai/artifact/x  ", "https://claude.ai/artifact/x"),
        ("https://example.com/a?b=c", "https://example.com/a?b=c"),
        ("HTTP://example.com", "HTTP://example.com"),
        ("localhost:8080/x", "http://localhost:8080/x"),
        ("127.0.0.1:3000", "http://127.0.0.1:3000"),
    ])
    func typedAddressesBecomeURLs(typed: String, expected: String) {
        #expect(WebAddress.url(fromTyped: typed)?.absoluteString == expected)
    }

    @Test(arguments: ["", "hello", "hello world", "mailto:a@b.com", "javascript:alert(1)", "file:///etc/hosts", "https://"])
    func textThatNamesNoPageIsRefused(typed: String) {
        #expect(WebAddress.url(fromTyped: typed) == nil)
    }

    @Test(arguments: [
        (ArtifactLinkOpening.besideChat, false, true),
        (.besideChat, true, false),
        (.browser, false, false),
        (.browser, true, true),
    ])
    func anArtifactLinkFollowsTheSettingAndCommandReversesIt(setting: ArtifactLinkOpening, commandHeld: Bool, inTab: Bool) {
        #expect(ArtifactLinkOpening.opensInWebTab(artifact, setting: setting, commandHeld: commandHeld) == inTab)
    }

    @Test(arguments: [false, true])
    func anyOtherLinkNeverOpensInAWebTab(commandHeld: Bool) {
        let url = URL(string: "https://example.com/artifact/abc")!
        #expect(!ArtifactLinkOpening.opensInWebTab(url, setting: .besideChat, commandHeld: commandHeld))
    }
}

struct WebOpenRequestTests {
    @Test func webOpenRoundTripsOverTheSocket() throws {
        let request = CLIRequest.openWeb(.init(url: "https://claude.ai/artifact/x", tabID: UUID(), select: false))
        let data = try JSONEncoder().encode(request)
        #expect(String(decoding: data, as: UTF8.self).contains("\"web.open\""))
        #expect(try JSONDecoder().decode(CLIRequest.self, from: data) == request)
    }
}

struct WebNavigationPolicyTests {
    private func url(_ text: String) -> URL { URL(string: text)! }

    @Test func webSchemesStayInTheTab() {
        #expect(WebAddress.policy(for: url("https://claude.ai"), userActivated: false) == .allowInTab)
        #expect(WebAddress.policy(for: url("http://localhost:3000"), userActivated: true) == .allowInTab)
    }

    @Test func otherSchemesOpenOnlyOnAClick() {
        #expect(WebAddress.policy(for: url("smb://host/share"), userActivated: false) == .cancel)
        #expect(WebAddress.policy(for: url("smb://host/share"), userActivated: true) == .openExternally)
        #expect(WebAddress.policy(for: url("mailto:a@b.c"), userActivated: true) == .openExternally)
        #expect(WebAddress.policy(for: url("mailto:a@b.c"), userActivated: false) == .cancel)
    }

    @Test func fileURLsNeverLeaveTheTab() {
        #expect(WebAddress.policy(for: url("file:///Applications"), userActivated: true) == .cancel)
        #expect(WebAddress.newWindowPolicy(for: url("file:///Applications"), userActivated: true) == .cancel)
    }

    @Test func newWindowsOpenWebURLsInTheBrowserAndOtherSchemesOnAClick() {
        #expect(WebAddress.newWindowPolicy(for: url("https://example.com"), userActivated: false) == .openExternally)
        #expect(WebAddress.newWindowPolicy(for: url("smb://host"), userActivated: false) == .cancel)
        #expect(WebAddress.newWindowPolicy(for: url("smb://host"), userActivated: true) == .openExternally)
        #expect(WebAddress.newWindowPolicy(for: url("data:text/html,hi"), userActivated: true) == .cancel)
    }
}
