import AppKit
import Combine
import Foundation
import GhosttyTerminal
import Observation
import os

/// One live terminal: its Ghostty surface state plus the exit tracking Plume
/// needs for status.
///
/// Lives as long as its tab, independent of whether the tab is on screen, so
/// hiding a tab never kills its process.
@MainActor
@Observable
final class TerminalSession {
    let id: UUID

    /// The wrapper's observable state, handed to `TerminalSurfaceView`.
    @ObservationIgnored let state: TerminalViewState

    private(set) var hasExited = false
    /// Nil until the process exits; true when it died while still running,
    /// which is how an abnormal exit is distinguished from a clean one.
    private(set) var exitedWhileProcessAlive: Bool?

    /// `TerminalViewState` is a Combine `ObservableObject`, whose `@Published`
    /// changes `@Observable` cannot see. Mirroring them into stored properties
    /// here is what lets SwiftUI views track the title without each one
    /// holding the state as an `@ObservedObject`.
    private(set) var title = ""
    private(set) var workingDirectory: String?

    /// Viewport geometry, mirrored for the same reason as `title`. This is
    /// the only readable evidence that a remount kept the surface: scroll
    /// position lives in ghostty's grid, so an unchanged offset across a
    /// task switch is what proves the surface was never rebuilt.
    private(set) var scrollbar: TerminalScrollbar?

    /// Mirrored for the same reason as `title`. `bellCount` only ever rises,
    /// so a change to it is a bell; the count itself is not shown anywhere.
    private(set) var bellCount = 0

    /// The last OSC 9 / OSC 777 desktop notification the program asked for.
    /// Mirrored as one value so a title and body always arrive together.
    private(set) var desktopNotification: DesktopNotification?

    struct DesktopNotification: Equatable {
        var title: String
        var body: String
        var at: Date
    }

    /// Fire whether or not any view shows this session: only the selected
    /// task's tabs are mounted, so alerts handled in a view never reach the
    /// user from any other task. `SurfaceManager` installs them.
    @ObservationIgnored var onBell: (() -> Void)?
    @ObservationIgnored var onDesktopNotification: ((DesktopNotification) -> Void)?

    /// Fires when the title changes, once per main-queue turn with the newest
    /// one. Ghostty's shell integration sets one as each command starts and
    /// ends.
    @ObservationIgnored var onTitleReport: (() -> Void)?

    /// Set once, by the view that started this session's shell.
    /// `TerminalHistoryStore.recordsHistory` decides it.
    @ObservationIgnored var recordsHistory = false

    /// The saved output this session's shell prints first, if any.
    @ObservationIgnored var replay: TerminalReplay?
    @ObservationIgnored var hasPrintedReplay = false
    @ObservationIgnored let createdAt = ContinuousClock.now
    @ObservationIgnored private var commandBoundaries = CommandBoundaries()

    /// The platform view presenting this session, held strongly.
    ///
    /// The view owns the Ghostty surface, which owns the PTY child, and
    /// `TerminalViewState.attachedView` is weak. Without this reference the
    /// view dies whenever SwiftUI unmounts it — on a task switch, say — and
    /// takes the running process with it. Holding it here is what makes
    /// "views never destroy surfaces" true.
    @ObservationIgnored private var hostedView: TerminalView?

    /// Whether the tab is on screen. AppKit finds a drop's destination by
    /// registration, not visibility, so a hidden terminal that stays
    /// registered takes the files dropped on the tab shown over it.
    @ObservationIgnored var isOnScreen = false {
        didSet {
            state.isSurfaceVisible = isOnScreen
            updateDropRegistration()
        }
    }

    /// The types the wrapper registers, which it exposes nowhere else.
    @ObservationIgnored private var dropTypes: [NSPasteboard.PasteboardType] = []

    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []

    init(id: UUID, options: TerminalSurfaceOptions) {
        self.id = id
        state = TerminalViewState(controller: GhosttyRuntime.shared.requireController())
        state.configuration = Self.pinningPath(options)
        state.onClose = { [weak self] processAlive in
            self?.markExited(processAlive: processAlive)
        }
        // Ghostty refuses every link found in the terminal while this is nil.
        state.onOpenURL = { [weak self] link, kind in
            guard let self else { return false }
            return TerminalLink.open(link, kind: kind, directory: linkDirectory)
        }
        // Read once, when the surface view is first made, so it must be set
        // before anything mounts this session.
        state.makePlatformView = { [weak self] in
            guard let self else { return TerminalView(frame: .zero) }
            return hostView()
        }

        state.$title
            .sink { [weak self] in
                self?.title = $0
                self?.onTitleReport?()
            }
            .store(in: &cancellables)
        state.$workingDirectory
            .sink { [weak self] in self?.workingDirectory = $0 }
            .store(in: &cancellables)
        state.$scrollbar
            .sink { [weak self] in self?.scrollbar = $0 }
            .store(in: &cancellables)
        state.$bellCount
            .sink { [weak self] in self?.recordBellCount($0) }
            .store(in: &cancellables)
        state.$lastDesktopNotificationAt
            .compactMap { $0 }
            .sink { [weak self] at in self?.captureDesktopNotification(at: at) }
            .store(in: &cancellables)
    }

    /// Gives the child this app's own `PATH` unless the caller set one.
    ///
    /// libghostty appends its executable's directory, `Contents/MacOS`, to the
    /// child's `PATH`. On a case-insensitive volume a shell then finds the app's
    /// `Plume` executable as `plume`, ahead of the tool in `~/.local/bin`, so
    /// `eval "$(plume init zsh)"` in a `.zshrc` launches a second copy of the
    /// app and never returns. A surface's own variables apply after that
    /// append, so an explicit `PATH` replaces it. An app launched from a
    /// terminal inherits that terminal's `Contents/MacOS` the same way, so
    /// every app bundle's `Contents/MacOS` and `Contents/Helpers` is dropped.
    /// This app's `Contents/Helpers` is then appended, so its own tool is
    /// found without the Command line switch.
    nonisolated static func pinningPath(
        _ options: TerminalSurfaceOptions,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        helpersDirectory: URL? = CommandLineHelper.bundledDirectory
    ) -> TerminalSurfaceOptions {
        guard options.envVars["PATH"] == nil, let path = environment["PATH"] else { return options }
        var pinned = options
        let filtered = CommandLineHelper.droppingAppDirectories(fromPath: path)
        pinned.envVars["PATH"] = CommandLineHelper.appending(helpersDirectory, toPath: filtered)
        return pinned
    }

    var isHostedInWindow: Bool {
        hostedView?.window != nil
    }

    /// Whether the event is a key aimed at this terminal or a pointer event
    /// landing inside its view.
    func isTarget(of event: NSEvent) -> Bool {
        guard let hostedView, let window = hostedView.window, event.window === window else { return false }
        if event.type == .keyDown {
            return (window.firstResponder as? NSView)?.isDescendant(of: hostedView) == true
        }
        let point = hostedView.superview?.convert(event.locationInWindow, from: nil) ?? .zero
        return hostedView.hitTest(point) != nil
    }

    var displayTitle: String {
        title.isEmpty ? "Terminal" : title
    }

    /// PID of the pty's foreground process group, for correlating this
    /// surface with the system process list. Nil until a view presents the
    /// surface and a process exists.
    var foregroundPid: pid_t? {
        state.attachedPlatformView?.foregroundPid
    }

    /// The screen as plain text: scrollback plus the active area, or only the
    /// alternate screen while a full-screen program shows one. Nil before the
    /// surface has a size.
    func screenText() -> String? {
        guard let grid else { return nil }
        return text(inRows: 0...TerminalScreenTail.rowLimit, columns: grid.columns)
    }

    /// The end of the normal screen, holding at least `lines` lines or
    /// `maxBytes` bytes when it has them. Nil before the surface has a size,
    /// and while a full-screen program hides the normal screen.
    func newestOutput(lines: Int, maxBytes: Int) -> String? {
        guard let grid else { return nil }
        let tail = TerminalScreenTail.read(
            lines: lines,
            maxBytes: maxBytes,
            gridRows: grid.rows,
            columns: grid.columns
        ) { text(inRows: $0, columns: grid.columns) }
        guard let tail else { return nil }
        // The alternate screen has no scrollback, so more than a screenful
        // is the normal one.
        if tail.isWholeScreen, tail.lineCount <= grid.rows, isRunningRawProgram { return nil }
        return tail.text
    }

    /// Whether the title just reported marks a command starting or ending.
    func isAtCommandBoundary() -> Bool {
        commandBoundaries.isBoundary(program: foregroundPid.flatMap(TerminalForeground.program(inFront:)))
    }

    private var isRunningRawProgram: Bool {
        guard let foregroundPid, let tty = state.attachedPlatformView?.ttyName else { return false }
        return TerminalForeground.program(inFront: foregroundPid) != nil && TerminalForeground.isRaw(tty: tty)
    }

    private var grid: (columns: Int, rows: Int)? {
        guard let size = state.surfaceSize, size.columns > 0, size.rows > 0 else { return nil }
        return (Int(size.columns), Int(size.rows))
    }

    private func text(inRows rows: ClosedRange<Int>, columns: Int) -> String? {
        state.surface?.readCells(rows.lowerBound * columns ... (rows.upperBound + 1) * columns - 1, columns: columns)?.text
    }

    /// Sends text and then presses Enter, for a composer outside the
    /// terminal.
    ///
    /// Two calls rather than a trailing `\r` in the text: the wrapper's text
    /// path is a *paste*, so a program with bracketed paste enabled receives
    /// the carriage return as content and leaves it sitting in the edit line
    /// unsent. Enter has to arrive as a keystroke.
    func submit(text: String) {
        guard !text.isEmpty else { return }
        state.paste(text: text)
        state.sendKey(.enter)
    }

    /// Advances Claude Code to its next permission mode.
    ///
    /// Claude Code has no command that *sets* a mode — `--permission-mode` is
    /// a launch flag, and a running session only steps through the modes on
    /// Shift+Tab. So this advances by one; the transcript reports where it
    /// landed.
    func cyclePermissionMode() {
        state.sendKey(.tab, modifiers: .shift)
    }

    /// The folder a relative path in the output is read against. A shell
    /// without Ghostty's integration never reports one, which leaves the
    /// folder it started in.
    var linkDirectory: String? {
        workingDirectory ?? TabDirectoryStore.shared.directory(forTab: id) ?? state.configuration.workingDirectory
    }

    /// Hands back the same view on every remount, so the surface it owns
    /// survives. A reused view may still be parented if SwiftUI mounted the
    /// new host before unmounting the old one; AppKit would reparent it
    /// anyway, and detaching first keeps the window transitions in order.
    private func hostView() -> TerminalView {
        if let hostedView {
            hostedView.removeFromSuperview()
            Log.ghostty.debug("Reused hosted view for tab \(self.id, privacy: .public)")
            return hostedView
        }
        let view = TerminalView(frame: .zero)
        hostedView = view
        dropTypes = view.registeredDraggedTypes
        updateDropRegistration()
        Log.ghostty.info("Created hosted view for tab \(self.id, privacy: .public)")
        return view
    }

    private func updateDropRegistration() {
        if isOnScreen {
            hostedView?.registerForDraggedTypes(dropTypes)
        } else {
            hostedView?.unregisterDraggedTypes()
        }
    }

    /// Releases the view, and so the surface and its process. Only
    /// `SurfaceManager` calls this, when the tab is actually closed.
    func releaseHostedView() {
        state.makePlatformView = nil
        hostedView?.removeFromSuperview()
        hostedView = nil
    }

    /// The wrapper publishes title, body and timestamp as three separate
    /// properties. The timestamp is written last, so reading the other two
    /// when it changes is what keeps a notification whole.
    private func captureDesktopNotification(at: Date) {
        let notification = DesktopNotification(
            title: state.lastDesktopNotificationTitle ?? "",
            body: state.lastDesktopNotificationBody ?? "",
            at: at
        )
        desktopNotification = notification
        onDesktopNotification?(notification)
    }

    private func recordBellCount(_ count: Int) {
        let rang = count > bellCount
        bellCount = count
        if rang { onBell?() }
    }

    private func markExited(processAlive: Bool) {
        hasExited = true
        exitedWhileProcessAlive = processAlive
        Log.ghostty.info("Surface \(self.id, privacy: .public) closed (processAlive: \(processAlive))")
    }
}
