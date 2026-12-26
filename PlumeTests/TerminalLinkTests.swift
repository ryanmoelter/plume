import AppKit
import Foundation
import GhosttyTerminal
import Testing
@testable import Plume

/// Terminal output is untrusted: only web and mail links reach Launch
/// Services, an existing file is only shown, and the rest is refused.
struct TerminalLinkTests {
    private func action(
        _ link: String, kind: TerminalOpenURLKind = .unknown, in directory: String? = "/work", existing: Set<String> = []
    ) -> TerminalLink.Action {
        TerminalLink.action(for: link, kind: kind, directory: directory) { existing.contains($0) }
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
        #expect(action("file://\(ProcessInfo.processInfo.hostName)/work/a%20b.txt", kind: .osc8, existing: existing) == shown)
        #expect(action("file://build-server.example/work/a%20b.txt", kind: .osc8, existing: existing) == .refuse)
        #expect(action("file:///work/missing.txt", kind: .osc8, existing: existing) == .refuse)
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
}
