import CoreServices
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
