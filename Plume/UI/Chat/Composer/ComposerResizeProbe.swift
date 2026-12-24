#if DEBUG
import AppKit
import SwiftUI

/// Logs where the chat composer's text and panel are after every Core
/// Animation commit, to the file named by `PLUME_COMPOSER_RESIZE_LOG`.
///
/// Rows are tab separated. `T` is a display link tick; `S` is the state one
/// run loop turn committed. Every y is measured down from the top of the
/// window's content view.
@MainActor
final class ComposerResizeProbe {
    static let shared = ComposerResizeProbe()

    private let file: FileHandle?
    private var started = false
    private var link: CADisplayLink?
    private var turnStart: CFTimeInterval = 0
    private var turnStartCPU: UInt64 = 0
    private var tick = 0
    private var panelUpdates = 0
    private weak var host: ScrollableComposerTextView?
    private weak var fieldEdge: NSView?
    private weak var panelEdge: NSView?

    private init() {
        guard let path = ProcessInfo.processInfo.environment["PLUME_COMPOSER_RESIZE_LOG"] else {
            file = nil
            return
        }
        FileManager.default.createFile(atPath: path, contents: nil)
        file = FileHandle(forWritingAtPath: path)
        write("#S\ttime\ttick\tbusyMs\tclipY\tline1Top\tfieldTop\tfieldHeight\thostTop\thostHeight\tdocHeight\tpanelTop\tpanelHeight\tpanelUpdates\tcaretTop\tcaretBottom\tshownLine1Top\tcpuMs")
    }

    var isEnabled: Bool { file != nil }

    enum Edge { case field, panel }

    func attach(_ view: NSView, as edge: Edge) {
        guard isEnabled else { return }
        switch edge {
        case .field: fieldEdge = view
        case .panel: panelEdge = view
        }
        start(on: view)
    }

    func panelHeightDidChange() { panelUpdates += 1 }

    private func start(on view: NSView) {
        guard !started, view.window != nil else { return }
        started = true
        link = view.window?.displayLink(target: self, selector: #selector(linkDidFire))
        link?.add(to: .main, forMode: .common)
        let wake = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, .min) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.turnStart = CACurrentMediaTime()
                self?.turnStartCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            }
        }
        // Core Animation commits from an observer of order 2,000,000.
        let sleep = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), wake, .commonModes)
        CFRunLoopAddObserver(CFRunLoopGetMain(), sleep, .commonModes)
    }

    @objc private func linkDidFire(_ link: CADisplayLink) {
        tick += 1
        write("T\t\(link.timestamp)\t\(tick)\t\(link.targetTimestamp)")
    }

    private func sample() {
        let now = CACurrentMediaTime()
        let busy = (now - turnStart) * 1000
        let cpu = CGFloat(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - turnStartCPU) / 1_000_000
        guard let fieldEdge, let root = fieldEdge.window?.contentView else { return }
        if host?.window == nil { host = Self.findHost(in: root) }
        guard let host else { return }
        let textView = host.composerTextView
        guard let scrollView = textView.enclosingScrollView, let layout = textView.textLayoutManager else { return }

        func top(_ view: NSView, _ y: CGFloat? = nil) -> CGFloat {
            let point = CGPoint(x: 0, y: y ?? (view.isFlipped ? 0 : view.bounds.height))
            let y = root.convert(point, from: view).y
            return root.isFlipped ? y : root.bounds.height - y
        }

        var line: CGRect = .zero
        layout.enumerateTextLayoutFragments(from: layout.documentRange.location, options: []) { fragment in
            line = fragment.layoutFragmentFrame
            return false
        }
        let lineY = line.minY + textView.textContainerOrigin.y
        var caret: CGRect = .zero
        if let window = textView.window {
            let screen = textView.firstRect(forCharacterRange: textView.selectedRange(), actualRange: nil)
            caret = root.convert(window.convertFromScreen(screen), from: nil)
            if !root.isFlipped { caret.origin.y = root.bounds.height - caret.maxY }
        }
        var shown = CGFloat.nan
        if let layer = textView.layer?.presentation(), let rootLayer = root.layer?.presentation() {
            let y = rootLayer.convert(CGPoint(x: 0, y: lineY), from: layer).y
            shown = rootLayer.contentsAreFlipped() == root.isFlipped && root.isFlipped ? y : rootLayer.bounds.height - y
        }
        let values: [CGFloat] = [
            busy, scrollView.contentView.bounds.minY, top(textView, lineY), top(fieldEdge), fieldEdge.bounds.height,
            top(host), host.bounds.height, textView.frame.height,
            panelEdge.map { top($0) } ?? .nan, panelEdge?.bounds.height ?? .nan, CGFloat(panelUpdates),
            caret.minY, caret.maxY, shown, cpu,
        ]
        write("S\t\(now)\t\(tick)\t" + values.map { String(format: "%.3f", $0) }.joined(separator: "\t"))
    }

    private func write(_ line: String) {
        file?.write(Data((line + "\n").utf8))
    }

    private static func findHost(in view: NSView) -> ScrollableComposerTextView? {
        if let host = view as? ScrollableComposerTextView { return host }
        for child in view.subviews {
            if let host = findHost(in: child) { return host }
        }
        return nil
    }
}

private struct ComposerResizeProbeEdge: NSViewRepresentable {
    let edge: ComposerResizeProbe.Edge

    final class ProbeView: NSView {
        var edge = ComposerResizeProbe.Edge.field
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { ComposerResizeProbe.shared.attach(self, as: edge) }
        }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.edge = edge
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {}
}

extension View {
    /// Reports this view's frame to `ComposerResizeProbe`.
    @ViewBuilder
    func composerResizeProbe(_ edge: ComposerResizeProbe.Edge) -> some View {
        if ComposerResizeProbe.shared.isEnabled {
            background { ComposerResizeProbeEdge(edge: edge) }
        } else {
            self
        }
    }
}
#endif
