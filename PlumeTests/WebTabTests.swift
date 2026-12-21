import AppKit
import CoreServices
import Foundation
import SwiftData
import SwiftUI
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

    @Test func splittingKeepsTheChatShownWhenItIsntTheFirstTab() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = TaskStore.addTab(to: task, kind: .agent, in: context)
        #expect(task.selectedTabID == chat.id)

        let web = TaskStore.openWebTab(url: artifact, besideTab: chat.id, in: task, context: context)

        #expect(task.paneSelectedTabIDs == [chat.id, web.id])
        #expect(task.selectedTabID == web.id)
    }

    @Test func aPageWithoutTheQueryOfAnOpenOneOpensAnotherTab() {
        let task = TaskStore.createTask(in: context, siblings: [])
        let results = TaskStore.openWebTab(url: URL(string: "https://example.com/search?q=1")!, in: task, context: context)
        let bare = TaskStore.openWebTab(url: URL(string: "https://example.com/search")!, in: task, context: context)
        defer { [results, bare].forEach { WebTabStore.shared.forget(tabID: $0.id) } }
        #expect(bare.id != results.id)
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

    @Test func aLinkFromAChatInTheUnfocusedPaneOpensOppositeThatChat() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        let terminal = TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.openInSplit(chat, side: .right, in: task)
        TaskStore.selectTab(terminal, in: task)
        #expect(chat.paneIndex == 1)
        #expect(task.focusedPane == 0)

        let web = TaskStore.openWebTab(url: artifact, besideTab: chat.id, in: task, context: context)

        #expect(web.paneIndex == 0)
        #expect(chat.paneIndex == 1)
        #expect(task.selectedTabID == web.id)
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

    @Test func aSelectedWebTabNeverNamesTheTask() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        let web = TaskStore.openWebTab(url: artifact, in: task, context: context)
        web.title = "My Artifact"
        task.lastFocusedAgentTabID = nil
        #expect(task.selectedTabID == web.id)

        let store = TitleStore()
        #expect(store.displayTitle(for: task) == "New task")
        store.setTitle("Agent work", forTab: chat.id, source: .reply)
        #expect(store.displayTitle(for: task) == "Agent work")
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

    @Test(arguments: [
        "", "hello", "hello world", "mailto:a@b.com", "javascript:alert(1)", "file:///etc/hosts", "https://",
        "https://user:pw@claude.ai/x", "claude.ai@evil.example", "https://claude.ai@evil.example/",
    ])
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
        #expect(ArtifactLinkOpening.opensInWebTab(artifact, setting: setting, labEnabled: true, commandHeld: commandHeld) == inTab)
    }

    @Test(arguments: ArtifactLinkOpening.allCases, [false, true])
    func withTheLabOffAnArtifactLinkAlwaysOpensInTheBrowser(setting: ArtifactLinkOpening, commandHeld: Bool) {
        #expect(!ArtifactLinkOpening.opensInWebTab(artifact, setting: setting, labEnabled: false, commandHeld: commandHeld))
    }

    @Test func anArtifactLinkCarryingAPasswordNeverOpensInAWebTab() {
        let url = URL(string: "https://user:secret@claude.ai/artifact/abc-123")!
        #expect(!ArtifactLinkOpening.opensInWebTab(url, setting: .besideChat, labEnabled: true, commandHeld: false))
    }

    @Test func aTabNotShownYetSavesNoQueryButStillLoadsIt() throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let url = URL(string: "https://example.com/file?token=secret")!
        let web = TaskStore.openWebTab(url: url, focusing: false, in: task, context: context)
        defer { WebTabStore.shared.forget(tabID: web.id) }

        #expect(web.webURL == "https://example.com/file")
        #expect(WebTabStore.shared.requestedURL(for: web.id) == url)
        #expect(TaskStore.webTab(showing: url, in: task)?.id == web.id)
    }

    @Test func aTabWhoseFirstLoadStoppedLoadsTheSameURLAgain() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        // Nothing listens on port 1, so the load fails before it commits.
        let url = URL(string: "http://127.0.0.1:1/page")!
        let web = TaskStore.openWebTab(url: url, in: task, context: context)
        defer { WebTabStore.shared.forget(tabID: web.id) }
        let page = WebTabStore.shared.page(for: web)
        #expect(!page.needsReload)
        for _ in 0..<500 where !page.needsReload { try await Task.sleep(for: .milliseconds(20)) }
        try #require(page.loadError != nil && page.needsReload)

        let again = TaskStore.openWebTab(url: url, in: task, context: context)

        #expect(again.id == web.id)
        #expect(page.loadError == nil)
        #expect(!page.needsReload)
    }

    @Test func anAnswerReachesOnlyTheRequestItWasGivenFor() throws {
        let page = WebTabPage(tabID: UUID(), didSaveURL: { _ in }, didChangeTitle: { _ in })
        defer { page.close() }
        var answers: [String] = []
        page.ask(WebPendingRequest(kind: .download, name: "a.pdf")) { answers.append("a \($0)") }
        let shown = try #require(page.pendingRequest)
        page.ask(WebPendingRequest(kind: .download, name: "b.pdf")) { answers.append("b \($0)") }

        page.answerPendingRequest(shown.id, allow: true)
        #expect(answers == ["a false"])
        #expect(page.pendingRequest?.name == "b.pdf")

        page.answerPendingRequest(try #require(page.pendingRequest).id, allow: true)
        #expect(answers == ["a false", "b true"])
    }

    @Test func aSignInPageKeepsTheClaudePageItStandsInFrontOf() throws {
        let login = try #require(URL(string: "https://claude.ai/login?returnTo=x"))
        let google = try #require(URL(string: "https://accounts.google.com/o/oauth2"))
        let site = try #require(URL(string: "https://example.com"))
        let headed = [site, artifact, login, google].reduce(nil) { WebTabPage.claudeDestination($0, headingTo: $1) }
        #expect(headed == artifact)
        #expect(WebTabPage.claudeDestination(headed, headingTo: site) == nil)
        #expect(WebTabPage.claudeDestination(nil, headingTo: login) == login)
        #expect(WebTabPage.claudeDestination(nil, headingTo: google) == nil)
    }

    @Test func requestsThatOnlyLookAlikeArentRepeats() {
        func request(_ url: String) -> WebPendingRequest {
            WebPendingRequest(kind: .openApp, name: "Zoom", target: "zoommtg://x/join", url: URL(string: url))
        }
        #expect(request("zoommtg://x/join?id=1").isRepeated(by: request("zoommtg://x/join?id=1")))
        #expect(!request("zoommtg://x/join?id=1").isRepeated(by: request("zoommtg://x/join?id=2")))
    }

    @Test func theLabIsOffUntilTurnedOnAndPersists() throws {
        let defaults = try #require(ScratchDefaults.make(suiteName: "WebTabTests-\(UUID().uuidString)"))
        let settings = AppSettings(defaults: defaults)
        #expect(!settings.labsWebTabsEnabled)
        settings.labsWebTabsEnabled = true
        #expect(AppSettings(defaults: defaults).labsWebTabsEnabled)
    }

    @Test func plumeOpenRefusesAURLOnlyWhileTheLabIsOffAndKeepsOpenTabs() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let chat = try #require(task.orderedTabs.first)
        var isEnabled = true
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        handler.webTabsEnabled = { isEnabled }
        handler.registerWindow(UUID(), .init(
            window: { nil },
            task: { id in task.id == id ? task : nil },
            taskIDForTab: { tabID in task.tabs.contains { $0.id == tabID } ? task.id : nil },
            context: context,
            reveal: { _ in }
        ))
        let request = CLIRequest.openWeb(.init(url: artifact.absoluteString, tabID: chat.id, select: false))

        let opened = await handler.handle(request)
        #expect(opened.ok)

        isEnabled = false
        let refused = await handler.handle(request)
        #expect(!refused.ok)
        #expect(refused.error == CLICommandHandler.webTabsOffMessage)
        #expect(task.liveTabs.filter { $0.kind == .web }.map(\.id) == [opened.tabID])
    }

    @Test(arguments: [false, true])
    func anyOtherLinkNeverOpensInAWebTab(commandHeld: Bool) {
        let url = URL(string: "https://example.com/artifact/abc")!
        #expect(!ArtifactLinkOpening.opensInWebTab(url, setting: .besideChat, labEnabled: true, commandHeld: commandHeld))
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
        #expect(WebAddress.policy(for: url("https://claude.ai")) == .allowInTab)
        #expect(WebAddress.policy(for: url("http://localhost:3000")) == .allowInTab)
        #expect(WebAddress.policy(for: url("blob:https://claude.ai/0b6c")) == .allowInTab)
    }

    @Test func otherSchemesAlwaysAskFirst() {
        #expect(WebAddress.policy(for: url("zoommtg://zoom.us/join")) == .askToOpen)
        #expect(WebAddress.policy(for: url("mailto:a@b.c")) == .askToOpen)
        #expect(WebAddress.newWindowPolicy(for: url("smb://host"), userActivated: false) == .askToOpen)
        #expect(WebAddress.newWindowPolicy(for: url("smb://host"), userActivated: true) == .askToOpen)
    }

    @Test func fileURLsNeverLeaveTheTab() {
        #expect(WebAddress.policy(for: url("file:///Applications")) == .cancel)
        #expect(WebAddress.newWindowPolicy(for: url("file:///Applications"), userActivated: true) == .cancel)
    }

    @Test func newWindowsOpenInTheBrowserOnlyOnAGesture() {
        #expect(WebAddress.newWindowPolicy(for: url("https://example.com"), userActivated: true) == .openExternally)
        #expect(WebAddress.newWindowPolicy(for: url("https://example.com"), userActivated: false) == .cancel)
        #expect(WebAddress.newWindowPolicy(for: url("data:text/html,hi"), userActivated: true) == .cancel)
    }

    @Test func aFrameNeverStartsADownload() {
        #expect(WebAddress.responsePolicy(isMainFrame: false, canShowMIMEType: false, isAttachment: false, beganWithGesture: true) == .cancel)
        #expect(WebAddress.responsePolicy(isMainFrame: false, canShowMIMEType: true, isAttachment: true, beganWithGesture: true) == .allow)
    }

    @Test func theMainFrameDownloadsWhatItCantShowOrIsServedAsAnAttachment() {
        #expect(WebAddress.responsePolicy(isMainFrame: true, canShowMIMEType: true, isAttachment: false, beganWithGesture: true) == .allow)
        #expect(WebAddress.responsePolicy(isMainFrame: true, canShowMIMEType: false, isAttachment: false, beganWithGesture: true) == .download)
        #expect(WebAddress.responsePolicy(isMainFrame: true, canShowMIMEType: true, isAttachment: true, beganWithGesture: true) == .download)
    }

    @Test func aDownloadTheUserDidntStartAsksFirst() {
        #expect(WebAddress.responsePolicy(isMainFrame: true, canShowMIMEType: false, isAttachment: false, beganWithGesture: false) == .askToDownload)
        #expect(WebAddress.responsePolicy(isMainFrame: true, canShowMIMEType: true, isAttachment: true, beganWithGesture: false) == .askToDownload)
        #expect(WebAddress.responsePolicy(isMainFrame: true, canShowMIMEType: true, isAttachment: false, beganWithGesture: false) == .allow)
        #expect(WebAddress.downloadPolicy(userActivated: true) == .download)
        #expect(WebAddress.downloadPolicy(userActivated: false) == .askToDownload)
    }

    @Test func onlyASettledWebPageIsSaved() {
        let page = url("https://claude.ai/artifact/abc")
        #expect(WebAddress.savedURL(for: page, isProvisional: false) == page)
        #expect(WebAddress.savedURL(for: page, isProvisional: true) == nil)
        #expect(WebAddress.savedURL(for: url("about:blank"), isProvisional: false) == nil)
        #expect(WebAddress.savedURL(for: url("mailto:a@b.c"), isProvisional: false) == nil)
        #expect(WebAddress.savedURL(for: url("blob:https://claude.ai/0b6c"), isProvisional: false) == nil)
        #expect(WebAddress.savedURL(for: url("data:text/html,hi"), isProvisional: false) == nil)
        #expect(WebAddress.savedURL(for: url("http://localhost:3000/x"), isProvisional: false) != nil)
        #expect(WebAddress.savedURL(for: nil, isProvisional: false) == nil)
    }

    @Test(arguments: [
        "https://claude.ai/login?returnTo=%2Fartifact%2Fabc",
        "https://claude.ai/login",
        "https://www.claude.ai/login/sso",
        "https://claude.ai/sso-callback?code=1",
        "https://auth.workos.com/sso/authorize",
        "https://api.workos.com/sso/authorize",
        "https://sso.claude.com/x",
        "https://accounts.google.com/o/oauth2/auth",
    ])
    func aSignInPageIsNeverSaved(address: String) {
        #expect(WebAddress.savedURL(for: url(address), isProvisional: false) == nil)
    }

    @Test(arguments: ["https://claude.ai/artifact/abc", "https://example.com/login", "https://claude.ai/loginless-page/x"])
    func aPageMerelyNamedLikeSignInIsSaved(address: String) {
        #expect(WebAddress.savedURL(for: url(address), isProvisional: false) == url(address))
    }

    @Test func aCrashReloadsOnlyWhenTheLastOneWasLongAgo() {
        let now = Date.now
        #expect(WebTabPage.reloadsAfterCrash(previousCrash: nil, now: now))
        #expect(!WebTabPage.reloadsAfterCrash(previousCrash: now.addingTimeInterval(-3), now: now))
        #expect(WebTabPage.reloadsAfterCrash(previousCrash: now.addingTimeInterval(-11), now: now))
    }

    @Test func aURLChangeCountsOnlyOnceTheViewSettles() {
        let page = url("https://claude.ai/artifact/abc")
        #expect(WebTabPage.settledURL(page, isLoading: true, hasProvisionalNavigation: false) == nil)
        #expect(WebTabPage.settledURL(page, isLoading: false, hasProvisionalNavigation: true) == nil)
        #expect(WebTabPage.settledURL(page, isLoading: false, hasProvisionalNavigation: false) == page)
    }

    @Test func onlyAClaudePageKeepsItsQueryAndFragment() {
        let artifact = url("https://www.claude.ai/artifact/abc?v=2#top")
        #expect(WebAddress.savedURL(for: artifact, isProvisional: false) == artifact)
        #expect(
            WebAddress.savedURL(for: url("https://example.com/cb?code=secret#access_token=t"), isProvisional: false)
                == url("https://example.com/cb")
        )
        #expect(
            WebAddress.savedURL(for: url("https://claude.ai.evil.example/x?code=1"), isProvisional: false)
                == url("https://claude.ai.evil.example/x")
        )
    }

    @Test func aSavedURLNeverCarriesAUserNameOrPassword() {
        #expect(WebAddress.savedURL(for: url("https://me:pw@claude.ai/artifact/abc"), isProvisional: false) == url("https://claude.ai/artifact/abc"))
        #expect(WebAddress.savedURL(for: url("https://claude.ai@evil.example/x"), isProvisional: false) == url("https://evil.example/x"))
    }

    @Test func aTabShowingAnotherSitesQueriedPageIsntReopenedForIt() {
        let page = url("https://example.com/search?q=1")
        #expect(!WebAddress.reopens(page, showing: page))
    }

    @Test func aTabThatFollowedALinkAwayLoadsTheArtifactAgain() {
        let artifact = url("https://claude.ai/artifact/abc")
        #expect(WebAddress.reopens(artifact, showing: url("https://example.com/elsewhere")))
        #expect(!WebAddress.reopens(artifact, showing: url("https://www.claude.ai/code/artifact/abc?x=1")))
    }

    @Test(arguments: [
        nil, "https://claude.ai/login?returnTo=%2Fartifact%2Fabc", "https://accounts.google.com/o/oauth2/auth", "about:blank",
    ])
    func aTabOnItsWayToTheArtifactIsLeftAlone(current: String?) {
        #expect(!WebAddress.reopens(url("https://claude.ai/artifact/abc"), showing: current.map(url)))
    }

    @Test func onlyTheHeldNavigationFailingEndsADownloadRequest() {
        let held = NSObject()
        #expect(WebTabPage.failureEndsRequest(holding: held, failed: held))
        #expect(!WebTabPage.failureEndsRequest(holding: held, failed: NSObject()))
        #expect(!WebTabPage.failureEndsRequest(holding: held, failed: nil))
        #expect(!WebTabPage.failureEndsRequest(holding: nil, failed: NSObject()))
        #expect(!WebTabPage.failureEndsRequest(holding: nil, failed: nil))
    }
}

struct WebDownloadDestinationTests {
    private let folder = URL(fileURLWithPath: "/Users/me/Downloads")

    private func destination(_ suggested: String, existing: Set<String> = []) -> String {
        WebDownloads.destination(suggested: suggested, in: folder) { existing.contains($0.lastPathComponent) }
            .lastPathComponent
    }

    @Test func aFreeNameIsKept() {
        #expect(destination("report.pdf") == "report.pdf")
    }

    @Test func aTakenNameIsNumbered() {
        #expect(destination("report.pdf", existing: ["report.pdf"]) == "report 2.pdf")
        #expect(destination("report.pdf", existing: ["report.pdf", "report 2.pdf"]) == "report 3.pdf")
        #expect(destination("README", existing: ["README"]) == "README 2")
    }

    @Test func aNameARunningDownloadHoldsIsNumbered() {
        let running: Set<URL> = [folder.appending(path: "report.pdf"), folder.appending(path: "report 2.pdf")]
        let file = WebDownloads.destination(suggested: "report.pdf", in: folder, reserved: running) { _ in false }
        #expect(file.lastPathComponent == "report 3.pdf")
    }

    @Test func aLongNameIsCutToFitWithItsNumberAndExtension() {
        let long = String(repeating: "é", count: 200) + ".pdf"
        let first = destination(long)
        let numbered = destination(long, existing: [first])
        #expect(first.utf8.count <= WebDownloads.maxNameBytes)
        #expect(numbered.utf8.count <= WebDownloads.maxNameBytes)
        #expect(first.hasSuffix("é.pdf"))
        #expect(numbered.hasSuffix("é 2.pdf"))
        #expect(numbered.utf8.count > WebDownloads.maxNameBytes - 4)
    }

    @Test func aCutNameCanBeWritten() throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "plume-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let name = String(repeating: "é", count: 300) + ".pdf"
        let first = WebDownloads.destination(suggested: name, in: temporary) { _ in false }
        let numbered = WebDownloads.destination(suggested: name, in: temporary) { $0 == first }
        try Data().write(to: first)
        try Data().write(to: numbered)
    }

    @Test func aNameWithAnOverlongExtensionKeepsItsEnd() {
        let name = destination("a." + String(repeating: "x", count: 300))
        #expect(name.utf8.count == WebDownloads.maxNameBytes)
        #expect(name.hasPrefix("a.x"))
    }

    @Test func aNameLosesTheCharactersThatDisguiseIt() {
        #expect(destination("invoice\u{202E}fdp.app") == "invoicefdp.app")
        #expect(destination("a\u{2066}b\u{2069}\u{200B}c\n.pdf") == "abc.pdf")
        #expect(WebPendingRequest(kind: .download, name: "x\u{202E}gpj.exe").name == "xgpj.exe")
    }

    @Test func aNameCantLeaveTheFolderOrHide() {
        let file = WebDownloads.destination(suggested: "../../etc/passwd", in: folder) { _ in false }
        #expect(file.deletingLastPathComponent().path == folder.path)
        #expect(!file.lastPathComponent.hasPrefix("."))
        #expect(destination(".hidden") == "hidden")
        #expect(destination("  ") == "Download")
    }
}

/// A page's action counts as the user's only within a second of a click or
/// key press the web view received, a click is one gesture from mouse-down to
/// mouse-up, and one gesture opens at most one window or download.
struct WebUserGestureTests {
    @Test func onlyAFreshUnmodifiedKeyPressIsAGesture() {
        let a: UInt16 = 0, escape: UInt16 = 53
        #expect(WebUserGesture.keyDownBegins(isRepeat: false, keyCode: a, modifiers: []))
        #expect(WebUserGesture.keyDownBegins(isRepeat: false, keyCode: a, modifiers: [.shift, .option]))
        #expect(!WebUserGesture.keyDownBegins(isRepeat: true, keyCode: a, modifiers: []))
        #expect(!WebUserGesture.keyDownBegins(isRepeat: false, keyCode: escape, modifiers: []))
        #expect(!WebUserGesture.keyDownBegins(isRepeat: false, keyCode: a, modifiers: [.command]))
    }

    @Test func aPageAsksWithoutAGestureOncePerNavigation() {
        var requests = WebGesturelessRequests()
        var admitted: [Bool] = []
        admitted.append(requests.admit(userActivated: false, latestGesture: 0))
        admitted.append(requests.admit(userActivated: false, latestGesture: 0))
        admitted.append(requests.admit(userActivated: true, latestGesture: 0))
        admitted.append(requests.admit(userActivated: false, latestGesture: 0))
        requests.pageNavigated()
        admitted.append(requests.admit(userActivated: false, latestGesture: 0))
        #expect(admitted == [true, false, true, false, true])
    }

    @Test func aClickLetsThePageAskAgain() {
        var requests = WebGesturelessRequests()
        let admitted = [3, 3, 4, 4].map { requests.admit(userActivated: false, latestGesture: $0) }
        #expect(admitted == [true, false, true, false])
    }

    @Test func noInputIsNoGesture() {
        var gesture = WebUserGesture()
        #expect(gesture.active(now: 100) == nil)
        let spent = gesture.spend(now: 100)
        #expect(!spent)
    }

    @Test func aGestureLastsOneSecond() {
        var gesture = WebUserGesture()
        gesture.begin(at: 100)
        #expect(gesture.active(now: 100.004) != nil)
        #expect(gesture.active(now: 101) != nil)
        #expect(gesture.active(now: 101.5) == nil)
        #expect(gesture.active(now: 99) == nil)
    }

    @Test func oneInputIsSpentOnce() {
        var gesture = WebUserGesture()
        gesture.begin(at: 100)
        let first = gesture.spend(now: 100.01)
        let second = gesture.spend(now: 100.02)
        gesture.begin(at: 105)
        let afterNextInput = gesture.spend(now: 105.01)
        #expect(first)
        #expect(!second)
        #expect(afterNextInput)
    }

    @Test func aClickIsOneGesture() {
        var gesture = WebUserGesture()
        gesture.begin(at: 100)
        let onMouseDown = gesture.spend(now: 100.01)
        gesture.extend(at: 100.1)
        let onMouseUp = gesture.spend(now: 100.11)
        #expect(onMouseDown)
        #expect(!onMouseUp)
    }

    @Test func aMouseUpKeepsALongPressAlive() {
        var gesture = WebUserGesture()
        gesture.begin(at: 100)
        gesture.extend(at: 105)
        let spent = gesture.spend(now: 105.5)
        #expect(spent)
    }

    @Test func aNavigationSpendsItsGestureLater() throws {
        var gesture = WebUserGesture()
        gesture.begin(at: 100)
        let id = try #require(gesture.active(now: 100.1))
        let first = gesture.spend(id)
        let second = gesture.spend(id)
        #expect(first)
        #expect(!second)
        #expect(gesture.isSpent(id))
        #expect(gesture.active(now: 100.2) == nil)
    }

    @Test func aRedirectKeepsTheGestureItsNavigationBeganWith() {
        let navigation = NSObject()
        var gestures = WebNavigationGestures()
        gestures.record(1, for: navigation)
        gestures.record(nil, for: navigation)
        #expect(gestures.gesture(for: navigation) == 1)
    }

    @Test func aNewNavigationReplacesTheGesture() {
        let first = NSObject()
        let second = NSObject()
        var gestures = WebNavigationGestures()
        gestures.record(1, for: first)
        gestures.record(nil, for: second)
        #expect(gestures.gesture(for: second) == nil)
        #expect(gestures.gesture(for: first) == nil)
    }

    @Test func withoutANamedNavigationTheLatestAnswerStands() {
        var gestures = WebNavigationGestures()
        #expect(gestures.gesture(for: nil) == nil)
        gestures.record(2, for: nil)
        #expect(gestures.gesture(for: nil) == 2)
        gestures.record(nil, for: nil)
        #expect(gestures.gesture(for: nil) == nil)
    }
}

struct WebDownloadQuarantineTests {
    @Test func aDownloadIsQuarantinedAsPlumesWithItsWebURLs() throws {
        let properties = WebDownloads.quarantineProperties(
            source: URL(string: "https://files.example.com/a.zip"), origin: URL(string: "https://claude.ai/artifact/x")
        )
        #expect(properties[kLSQuarantineAgentNameKey as String] as? String == "Plume")
        #expect(properties[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeWebDownload as String)
        #expect(properties[kLSQuarantineDataURLKey as String] as? URL == URL(string: "https://files.example.com/a.zip"))
        #expect(properties[kLSQuarantineOriginURLKey as String] as? URL == URL(string: "https://claude.ai/artifact/x"))
    }

    @Test func aBlobSourceIsLeftOut() {
        let properties = WebDownloads.quarantineProperties(source: URL(string: "blob:https://claude.ai/0b6c"), origin: nil)
        #expect(properties[kLSQuarantineDataURLKey as String] == nil)
        #expect(properties[kLSQuarantineOriginURLKey as String] == nil)
    }

    @Test func anUnquarantinedFileGetsQuarantined() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "plume-quarantine-\(UUID().uuidString).txt")
        try Data("hi".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        WebDownloads.quarantine(file, source: URL(string: "https://example.com/hi.txt"), origin: nil)

        let properties = try #require(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
        #expect(properties[kLSQuarantineAgentNameKey as String] as? String == "Plume")
    }
}

/// A download request holding WebKit's decision keeps the view loading, but
/// the tab shows waiting, not loading: no progress line and Reload, not Stop.
struct WebNavigationStateTests {
    private func state(isLoading: Bool = false, waiting: Bool = false, hasPage: Bool = true, hasError: Bool = false) -> WebNavigationState {
        WebNavigationState(
            hasPage: hasPage, isLoading: isLoading, hasError: hasError, isWaitingOnRequest: waiting,
            canGoBack: false, canGoForward: false
        )
    }

    @Test func aLoadingPageShowsLoadingAndCanStop() {
        #expect(state(isLoading: true).showsLoading)
        #expect(state(isLoading: true).canStop)
    }

    @Test func aPageWaitingOnARequestShowsNoLoadingAndCanOnlyReload() {
        let waiting = state(isLoading: true, waiting: true)
        #expect(!waiting.showsLoading)
        #expect(!waiting.canStop)
        #expect(waiting.canReload)
    }

    @Test func aBlankTabCanNeitherReloadNorStop() {
        let blank = state(hasPage: false)
        #expect(!blank.canReload)
        #expect(!blank.canStop)
        #expect(state(hasPage: false, hasError: true).canReload)
    }
}

/// The web tab's chords act only through the Tab menu, which a focused web
/// tab enables, and a terminal never gives them up.
@MainActor
struct WebShortcutTests {
    @Test func theWebActionsShipWithSafarisChordsExceptBackAndForward() {
        #expect(ShortcutAction.openLocation.defaultShortcut == MenuShortcut("l"))
        #expect(ShortcutAction.reloadPage.defaultShortcut == MenuShortcut("r"))
        #expect(ShortcutAction.stopLoading.defaultShortcut == MenuShortcut("."))
        // ⌘[ and ⌘] already belong to Previous and Next Task.
        #expect(ShortcutAction.goBack.defaultShortcut == nil)
        #expect(ShortcutAction.goForward.defaultShortcut == nil)
    }

    @Test func noWebChordCollidesWithAnotherDefault() {
        let web = ShortcutAction.webTabActions.compactMap(\.defaultShortcut)
        let others = PlumeShortcuts.all(with: ShortcutBindings())
            + ShortcutAction.composerFormattingActions.compactMap(\.defaultShortcut)
            + PlumeShortcuts.reserved
        for chord in web {
            #expect(!others.contains(chord), "\(chord.displayName) is bound twice")
        }
    }

    @Test func aTerminalKeepsTheWebChords() {
        let claimed = PlumeShortcuts.all(with: ShortcutBindings())
        for character in ["l", "r", "."] {
            #expect(!TerminalShortcutMonitor.isClaimed(shortcuts: claimed, characters: character, flags: .command))
        }
        #expect(ShortcutAction.webTabActions.allSatisfy { !ShortcutAction.menuActions.contains($0) })
    }

    @Test func aRebindReachesTheWebMenuItems() {
        let root = NSMenu()
        let tab = NSMenuItem(title: "Tab", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Tab")
        for action in ShortcutAction.webTabActions {
            submenu.addItem(NSMenuItem(title: action.label, action: nil, keyEquivalent: ""))
        }
        tab.submenu = submenu
        root.addItem(tab)

        var bindings = ShortcutBindings()
        bindings.assign(MenuShortcut("[", modifiers: [.command, .option]), to: .goBack)
        let applied = ShortcutMenuApplier.apply(bindings, to: root)

        #expect(Set(ShortcutAction.webTabActions).isSubset(of: applied))
        #expect(ShortcutMenuApplier.item(titled: "Back", in: root)?.keyEquivalent == "[")
        #expect(ShortcutMenuApplier.item(titled: "Open Location…", in: root)?.keyEquivalent == "l")
    }
}

/// The bar follows the latest download to start, an ended download stays
/// ended, and progress is reported in hundredths.
struct WebDownloadNoticeTests {
    private let first = WebDownload(name: "a.zip", state: .running(fraction: 0.5))
    private let second = WebDownload(name: "b.zip", state: .running(fraction: nil))

    @Test func progressIsRoundedAndUnknownWithoutASize() {
        #expect(WebDownload.fraction(completed: 1, total: 3) == 0.33)
        #expect(WebDownload.fraction(completed: 5, total: 0) == nil)
        #expect(WebDownload.fraction(completed: 5, total: -1) == nil)
        #expect(WebDownload.fraction(completed: 9, total: 4) == 1)
    }

    @Test func aDownloadsOwnProgressAndEndShow() {
        var update = first
        update.state = .running(fraction: 0.75)
        #expect(WebDownload.shown(current: first, update: update) == update)
        update.state = .finished(URL(filePath: "/tmp/a.zip"))
        #expect(WebDownload.shown(current: first, update: update) == update)
    }

    @Test func lateProgressNeverReopensAnEndedDownload() {
        var ended = first
        ended.state = .failed
        #expect(WebDownload.shown(current: ended, update: first) == ended)
    }

    @Test func anotherDownloadShowsOnlyOnceTheShownOneEnds() {
        var ended = second
        ended.state = .failed
        #expect(WebDownload.shown(current: second, update: first) == second)
        #expect(WebDownload.shown(current: ended, update: first) == first)
    }
}

/// A page's dialog is answered exactly once: by the user, by a navigation,
/// or by closing the tab, and a second dialog is cancelled at once.
@MainActor
struct WebDialogTests {
    private func page() -> WebTabPage {
        WebTabPage(tabID: UUID(), didSaveURL: { _ in }, didChangeTitle: { _ in })
    }

    private func dialog(_ kind: WebDialog.Kind = .confirm, host: String = "example.com") -> WebDialog {
        WebDialog(kind: kind, host: host, message: "Sure?", defaultText: "")
    }

    @Test func theTitleNamesTheFramesHost() {
        #expect(dialog(host: "example.com").title == "example.com says:")
        #expect(dialog(host: "").title == "This page says:")
        #expect(!dialog(.alert).hasCancel)
        #expect(dialog(.prompt).hasCancel)
    }

    @Test func anAnswerRunsOnce() {
        let page = page()
        var answers: [String?] = []
        page.present(dialog(.prompt)) { answers.append($0) }
        page.answerDialog("hi")
        page.answerDialog(nil)
        #expect(answers == ["hi"])
        #expect(page.pendingDialog == nil)
    }

    @Test func aSecondDialogIsCancelledAndTheFirstStays() {
        let page = page()
        var answers: [String?] = []
        let first = dialog()
        page.present(first) { answers.append($0) }
        page.present(dialog(.prompt)) { answers.append($0 ?? "cancelled") }
        #expect(answers == ["cancelled"])
        #expect(page.pendingDialog == first)
    }

    @Test func navigatingOrClosingCancels() {
        let page = page()
        var answers: [String?] = []
        page.present(dialog()) { answers.append($0) }
        page.load(URL(string: "https://example.com")!)
        page.present(dialog()) { answers.append($0) }
        page.close()
        #expect(answers == [nil, nil])
        #expect(page.pendingDialog == nil)
    }
}

/// At rest the address bar shows the host and path with the registrable
/// domain apart, never a user name or password, and a host in punycode.
struct WebAddressDisplayTests {
    private func url(_ text: String) -> URL { URL(string: text)! }

    private func parts(_ text: String) -> WebAddressParts? {
        WebAddress.restingParts(for: url(text))
    }

    @Test func theRegistrableDomainStandsApart() {
        #expect(parts("https://claude.ai.evil.example/artifact/x?a=1#b") == WebAddressParts(subdomain: "claude.ai.", domain: "evil.example", rest: "/artifact/x"))
        #expect(parts("https://claude.ai/") == WebAddressParts(subdomain: "", domain: "claude.ai", rest: ""))
        #expect(parts("https://www.example.co.uk/a") == WebAddressParts(subdomain: "www.", domain: "example.co.uk", rest: "/a"))
        #expect(parts("http://localhost:3000/x") == WebAddressParts(subdomain: "http://", domain: "localhost", rest: ":3000/x"))
        #expect(parts("https://10.0.0.12/") == WebAddressParts(subdomain: "", domain: "10.0.0.12", rest: ""))
    }

    @Test func aUserNameOrPasswordNeverShows() {
        #expect(parts("https://claude.ai@evil.example/") == WebAddressParts(subdomain: "", domain: "evil.example", rest: ""))
        #expect(WebAddress.displayString(for: url("https://claude.ai:pw@evil.example/x?y")) == "https://evil.example/x?y")
        #expect(WebAddress.displayString(for: url("https://example.com/x?y")) == "https://example.com/x?y")
    }

    @Test func anInternationalHostShowsInPunycode() {
        #expect(parts("https://\u{0430}pple.com/")?.domain == "xn--pple-43d.com")
        #expect(parts("https://B\u{00DC}CHER.de/")?.domain == "xn--bcher-kva.de")
    }

    @Test func aPageWithNoHostShowsWhole() {
        #expect(WebAddress.restingParts(for: nil) == nil)
        #expect(parts("about:blank") == nil)
        #expect(parts("data:text/html,hi") == WebAddressParts(subdomain: "", domain: "", rest: "data:text/html,hi"))
        let long = parts("data:text/plain," + String(repeating: "a", count: 500))
        #expect(long?.rest.count == 200)
        #expect(long?.rest.hasSuffix("…") == true)
    }

    @Test func anAppRequestShowsTheSchemeHostAndPathOnly() {
        #expect(WebAddress.requestTarget(for: url("zoommtg://zoom.us/join?confno=1&pwd=x#y")) == "zoommtg://zoom.us/join")
        #expect(WebAddress.requestTarget(for: url("mailto:a@b.com?subject=hi")) == "mailto:a@b.com")
        #expect(WebAddress.requestTarget(for: url("x-app://user:pw@host/p")) == "x-app://host/p")
    }
}
