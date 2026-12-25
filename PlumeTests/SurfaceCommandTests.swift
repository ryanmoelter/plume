import AppKit
import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
@testable import Plume

/// Locks down that a terminal actually runs the command it was given.
///
/// Two surfaces created back-to-back is the case that regressed: ghostty
/// borrows the command pointer past `ghostty_surface_new`, so the second
/// surface's creation used to clobber the first's string and both fell back to
/// a bare login shell. See `GhosttyCommandStorage`.
@MainActor
@Suite(.serialized, .hangGuard) struct SurfaceCommandTests {
    @Test func backToBackSurfacesBothRunTheirOwnCommand() async throws {
        let first = try Probe()
        let second = try Probe()
        defer {
            first.close()
            second.close()
        }

        await first.waitForOutput()
        await second.waitForOutput()
        #expect(first.output == first.marker, "first surface did not run its command")
        #expect(second.output == second.marker, "second surface did not run its command")
    }

    /// libghostty appends `Contents/MacOS` to a child's PATH, where `plume`
    /// finds the app's own `Plume` executable on a case-insensitive volume.
    @Test func surfacePathLeavesOutTheAppExecutableDirectory() async throws {
        let probe = try Probe(printing: "$PATH")
        defer { probe.close() }

        await probe.waitForOutput()
        let path = try #require(probe.output, "surface did not run its command")
        let executableDirectory = try #require(Bundle.main.executableURL).deletingLastPathComponent().path
        #expect(!path.split(separator: ":").contains { $0 == executableDirectory }, "PATH: \(path)")
        let processPath = try #require(ProcessInfo.processInfo.environment["PATH"])
        let helpersDirectory = CommandLineHelper.bundledURL?.deletingLastPathComponent()
        #expect(path == CommandLineHelper.appending(helpersDirectory, toPath: processPath))
    }

    @Test func oneSurfaceAloneRunsItsCommand() async throws {
        let only = try Probe()
        defer { only.close() }
        await only.waitForOutput()
        #expect(only.output == only.marker, "lone surface did not run its command")
    }

    /// One terminal, its surface and window, whose command writes a line to a
    /// file of its own. The file outlives the command, so a stalled run can't
    /// look for it too late.
    @MainActor
    private struct Probe {
        let marker = "PlumeSurfaceCommandTest-\(UUID().uuidString)"
        private let directory: URL
        private let window: NSWindow
        private let session: TerminalSession

        private var outputFile: URL { directory.appending(path: "output") }

        var output: String? { try? String(contentsOf: outputFile, encoding: .utf8) }

        /// `text` is expanded by the shell; nil prints the marker.
        init(printing text: String? = nil) throws {
            try #require(CGDisplayIsAsleep(CGMainDisplayID()) == 0, "ghostty can't create a surface while the display is asleep")
            directory = FileManager.default.temporaryDirectory.appending(path: marker)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "output").path
            let script = "printf %s \"\(text ?? marker)\" > \"\(file).partial\" && mv \"\(file).partial\" \"\(file)\""
            session = TerminalSession(
                id: UUID(),
                options: TerminalSurfaceOptions(
                    workingDirectory: NSTemporaryDirectory(),
                    command: "/bin/sh -c '\(script)'"
                )
            )

            let host = NSHostingView(rootView: TerminalTabView(session: session))
            host.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            window = NSWindow(
                contentRect: host.frame,
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
        }

        /// Returns once the command has written its output, or after 600 polls.
        /// That is about 30 seconds of a responsive main actor, and a stall
        /// uses up only one poll. Leaving this to the hang guard would take
        /// longer than CI's watchdog allows when no surface runs its command.
        ///
        /// A surface spawns when it is first laid out, so this lays the window
        /// out itself rather than wait for a display.
        func waitForOutput() async {
            for _ in 0..<600 {
                if FileManager.default.fileExists(atPath: outputFile.path) || Task.isCancelled { return }
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        func close() {
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
