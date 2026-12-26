import AppKit
import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
@testable import Plume

/// Terminal output is untrusted: only web and mail links reach Launch
/// Services, an existing file is only shown, and the rest is refused.
struct TerminalLinkTests {
    private func action(
        _ link: String, kind: TerminalOpenURLKind = .unknown, in directory: String? = "/work",
        hostNames: [String] = [], existing: Set<String> = []
    ) -> TerminalLink.Action {
        TerminalLink.action(for: link, kind: kind, directory: directory, hostNames: { hostNames }) { existing.contains($0) }
    }

    @Test(arguments: [TerminalOpenURLKind.unknown, .osc8], [
        "http://localhost:8080/a?b=1#c", "HTTPS://example.com", "mailto:someone@example.com",
    ])
    func webAndMailLinksOpen(kind: TerminalOpenURLKind, link: String) throws {
        #expect(action(link, kind: kind) == .open(try #require(URL(string: link))))
    }

    @Test(arguments: [TerminalOpenURLKind.unknown, .osc8], [
        "javascript:alert(1)", "ssh://host", "ftp://host/file", "tel:5551234", "x-apple.systempreferences:", "vscode://file/a",
        "https:", "http:///path", "",
    ])
    func otherLinksAreRefused(kind: TerminalOpenURLKind, link: String) {
        #expect(action(link, kind: kind) == .refuse)
    }

    @Test(arguments: [
        ("src/main.swift", "/work/src/main.swift"),
        ("./a.txt", "/work/a.txt"),
        ("../other/a.txt", "/other/a.txt"),
        ("my file 100%20.txt", "/work/my file 100%20.txt"),
        ("/etc/hosts", "/etc/hosts"),
        ("~/notes.md", NSHomeDirectory() + "/notes.md"),
        ("src/main.swift:12", "/work/src/main.swift"),
        ("src/main.swift:12:3:", "/work/src/main.swift"),
        ("Makefile:12", "/work/Makefile"),
        ("Makefile:12", "/work/Makefile:12"),
    ])
    func anExistingPathIsShown(link: String, path: String) {
        #expect(action(link, existing: [path]) == .show(URL(filePath: path)))
    }

    @Test func aPathThatResolvesToNothingIsRefused() {
        #expect(action("missing.txt") == .refuse)
        #expect(action("a.txt", in: nil, existing: ["/work/a.txt"]) == .refuse)
    }

    @Test(arguments: ["Tool.app", "run.command", "script.sh", "bin/tool"])
    func aProgramIsShownNeverOpened(link: String) {
        let path = "/work/\(link)"
        #expect(action(link, existing: [path]) == .show(URL(filePath: path)))
        #expect(action("file://\(path)", kind: .osc8, existing: [path]) == .show(URL(filePath: path)))
    }

    @Test func aFileLinkCountsOnlyOnThisMac() {
        let shown = TerminalLink.Action.show(URL(filePath: "/work/a b.txt"))
        let existing: Set = ["/work/a b.txt"]
        #expect(action("file:///work/a%20b.txt", kind: .osc8, existing: existing) == shown)
        #expect(action("file://localhost/work/a%20b.txt", kind: .osc8, existing: existing) == shown)
        let hostNames = ["studio.local", "Mac.localdomain"]
        for host in ["studio.local", "Studio", "mac.localdomain"] {
            #expect(action("file://\(host)/work/a%20b.txt", kind: .osc8, hostNames: hostNames, existing: existing) == shown)
        }
        #expect(action("file://build-server.example/work/a%20b.txt", kind: .osc8, hostNames: hostNames, existing: existing) == .refuse)
        #expect(action("file:///work/missing.txt", kind: .osc8, existing: existing) == .refuse)
    }

    @Test func bothNamesOfThisMacCount() throws {
        var buffer = [CChar](repeating: 0, count: 256)
        try #require(gethostname(&buffer, buffer.count) == 0)
        let names = TerminalLink.ownHostNames()
        #expect(names.contains(ProcessInfo.processInfo.hostName))
        #expect(names.contains(String(cString: buffer)))
    }

    @Test(arguments: [
        ("https://x.com/a%20b/ü", "https://x.com/a%20b/%C3%BC"),
        ("https://x.com/a%20b/[1]", "https://x.com/a%20b/%5B1%5D"),
        ("https://x.com/?q=a%7Cb|c", "https://x.com/?q=a%7Cb%7Cc"),
        ("https://x.com/100%/a%20b", "https://x.com/100%25/a%20b"),
        ("https://x.com/a%20b#c#d", "https://x.com/a%20b#c%23d"),
        ("https://ü.com/a%20b/ü", "https://xn--tda.com/a%20b/%C3%BC"),
        ("http://[::1]:80/a%20b/[1]", "http://[::1]:80/a%20b/%5B1%5D"),
        ("mailto:a@b.com?subject=a%20b ü", "mailto:a@b.com?subject=a%20b%20%C3%BC"),
    ])
    func aLinkKeepsItsEscapes(link: String, opened: String) throws {
        #expect(action(link) == .open(try #require(URL(string: opened, encodingInvalidCharacters: false))))
    }

    @Test(arguments: [
        ("file:///work/a%20b [1].txt", "/work/a b [1].txt"),
        ("file:///work/a%20b%5B1%5D.txt", "/work/a b[1].txt"),
        ("file:///work/[id]/ü.txt", "/work/[id]/ü.txt"),
        ("file:///work/100%.txt", "/work/100%.txt"),
    ])
    func aFileLinkIsDecodedOnce(link: String, path: String) {
        #expect(action(link, kind: .osc8, existing: [path]) == .show(URL(filePath: path)))
    }

    @Test func filesGhosttyWritesAreLeftToIt() {
        #expect(action("/tmp/screen.txt", kind: .text, existing: ["/tmp/screen.txt"]) == .leaveToGhostty)
        #expect(action("/tmp/screen.html", kind: .html, existing: ["/tmp/screen.html"]) == .leaveToGhostty)
    }
}

@MainActor
struct TerminalSessionHostTests {
    private func session() -> TerminalSession {
        GhosttyRuntime.shared.start()
        return TerminalSession(id: UUID(), options: TerminalSurfaceOptions())
    }

    /// The path doesn't exist, so taking the link opens nothing.
    @Test func aSessionTakesEveryLinkFoundInItsOutput() throws {
        let session = session()
        let onOpenURL = try #require(session.state.onOpenURL)
        #expect(onOpenURL("/plume-tests/missing", .unknown))
        #expect(onOpenURL("/plume-tests/missing", .osc8))
        #expect(!onOpenURL("/plume-tests/missing", .text))
    }

    @Test func onlyATerminalOnScreenTakesDrops() throws {
        let session = session()
        let view = try #require(session.state.makePlatformView?())
        defer { session.releaseHostedView() }
        #expect(view.registeredDraggedTypes.isEmpty)
        session.isOnScreen = true
        #expect(view.registeredDraggedTypes.contains(.fileURL))
        session.isOnScreen = false
        #expect(view.registeredDraggedTypes.isEmpty)
    }

    /// Bash and any shell without Ghostty's integration never report a folder.
    @Test func aRelativePathFallsBackToTheLaunchFolder() {
        GhosttyRuntime.shared.start()
        let session = TerminalSession(id: UUID(), options: TerminalSurfaceOptions(workingDirectory: "/work"))
        #expect(session.linkDirectory == "/work")
        TabDirectoryStore.shared.setDirectory("/moved", forTab: session.id)
        defer { TabDirectoryStore.shared.forget(tabID: session.id) }
        #expect(session.linkDirectory == "/moved")
    }

    /// Refreshing a tab puts a new session in the view that showed the old one.
    @Test func aReplacedSessionGetsItsOwnViewAndTakesDrops() throws {
        let (old, new) = (session(), session())
        let host = NSHostingView(rootView: TerminalTabView(session: old))
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
            new.releaseHostedView()
        }
        host.layoutSubtreeIfNeeded()
        #expect(try #require(terminalView(in: host)).registeredDraggedTypes.contains(.fileURL))

        old.releaseHostedView()
        host.rootView = TerminalTabView(session: new)
        host.layoutSubtreeIfNeeded()
        #expect(new.isOnScreen)
        #expect(new.isHostedInWindow)
        #expect(try #require(terminalView(in: host)).registeredDraggedTypes.contains(.fileURL))
    }

    private func terminalView(in view: NSView) -> TerminalView? {
        (view as? TerminalView) ?? view.subviews.lazy.compactMap(terminalView).first
    }
}
