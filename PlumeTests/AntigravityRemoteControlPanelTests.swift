import AppKit
import SwiftUI
import Testing
@testable import Plume

/// The panel as a sheet that grows from disconnected, to connected, to a pairing
/// code. The devices list must take no more than its rows, or the sheet has no
/// room left for a line of the panel's text. In a short window it keeps one row.
@MainActor
@Suite(.hangGuard)
struct AntigravityRemoteControlPanelTests {
    @Test(arguments: [true, false], [800.0, 600.0])
    func devicesListTakesOnlyItsRow(showsExpiry: Bool, windowHeight: CGFloat) async throws {
        let remote = AntigravityRemoteControl(backend: PairingBackend(showsExpiry: showsExpiry))
        let window = NSWindow(contentViewController: NSHostingController(rootView: Host(remote: remote, height: windowHeight)))
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -3000, y: -3000))
        window.orderBack(nil)
        defer {
            window.attachedSheet.map { window.endSheet($0) }
            window.close()
        }

        _ = try await settledSheet(of: window)
        await remote.setEnabled(true)
        _ = try await settledSheet(of: window)
        try #require(remote.devices.count == 1)

        for code in ["AGY-FAKE-0001", "AGY-FAKE-0002"] {
            await remote.startPairing()
            try #require(remote.pairing?.code == code)
            try #require((remote.pairing?.expiresText != nil) == showsExpiry)
            let sheet = try await settledSheet(of: window)

            let devices = try #require(scrollView(in: sheet.contentView))
            let rows = try #require(devices.documentView)
            #expect(devices.frame.height == rows.frame.height)
        }
    }

    /// The fake, optionally with the expiry line left out of `pair`.
    private actor PairingBackend: AntigravityRemoteControlBackend {
        private let fake = FakeAntigravityRemoteControlBackend(server: .make(scenario: .default))
        private let showsExpiry: Bool

        init(showsExpiry: Bool) {
            self.showsExpiry = showsExpiry
        }

        func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult {
            let result = try await fake.run(arguments: arguments)
            guard !showsExpiry, arguments.first == "pair" else { return result }
            let lines = result.stdout.split(separator: "\n").filter { !$0.hasPrefix("Expires") }
            return AntigravityRemoteControlCommandResult(
                stdout: lines.joined(separator: "\n"), stderr: result.stderr, exitCode: result.exitCode
            )
        }
    }

    private struct Host: View {
        let remote: AntigravityRemoteControl
        let height: CGFloat

        var body: some View {
            Color.clear
                .frame(width: 900, height: height)
                .sheet(isPresented: .constant(true)) { AntigravityRemoteControlPanel(remote: remote) }
        }
    }

    /// The attached sheet once its height has stopped changing.
    private func settledSheet(of window: NSWindow) async throws -> NSWindow {
        var height: CGFloat = 0
        var unchanged = 0
        while unchanged < 10 {
            try await Task.sleep(for: .milliseconds(50))
            let current = window.attachedSheet?.frame.height ?? 0
            unchanged = current > 0 && current == height ? unchanged + 1 : 0
            height = current
        }
        return try #require(window.attachedSheet)
    }

    private func scrollView(in view: NSView?) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        return view?.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
