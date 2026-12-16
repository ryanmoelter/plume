import AppKit
import Observation
import os
import QuartzCore
import SwiftUI

/// Which side a tab's content enters from: the side of the strip the picked
/// tab sits on, relative to the tab it replaces.
enum TabSwitchDirection: Equatable {
    case fromLeading
    case fromTrailing
    /// The outgoing tab is gone from the strip, so there is no side to name.
    case none

    /// The sign of the incoming content's starting offset.
    var sign: CGFloat {
        switch self {
        case .fromLeading: -1
        case .fromTrailing: 1
        case .none: 0
        }
    }
}

/// One pane whose shown tab changed.
struct PaneSwitch: Equatable {
    let pane: Int
    let outgoingTabID: UUID
    let incomingTabID: UUID
    let direction: TabSwitchDirection
}

enum TabSwitchPlan {
    /// `before` and `after` are `WorkTask.paneTabIDs`, one entry per pane;
    /// `order` is every tab in strip order, pane by pane, as it was before.
    /// A split opening or closing moves every pane, so it plans nothing.
    static func paneSwitches(before: [UUID], after: [UUID], order: [UUID]) -> [PaneSwitch] {
        guard before.count == after.count else { return [] }
        return zip(before, after).enumerated().compactMap { pane, ids in
            let (outgoing, incoming) = ids
            guard outgoing != incoming else { return nil }
            return PaneSwitch(
                pane: pane,
                outgoingTabID: outgoing,
                incomingTabID: incoming,
                direction: direction(from: outgoing, to: incoming, order: order)
            )
        }
    }

    static func direction(from outgoing: UUID, to incoming: UUID, order: [UUID]) -> TabSwitchDirection {
        guard let from = order.firstIndex(of: outgoing), let to = order.firstIndex(of: incoming) else { return .none }
        return to > from ? .fromTrailing : .fromLeading
    }

    /// Reads only the selection, so adding, closing, reordering or moving a
    /// tab doesn't count as a switch.
    static func observeSelection(of task: WorkTask) {
        _ = task.selectedTabID
        _ = task.paneSelectedTabIDsRaw
    }

    /// Only a changed selection animates. Anything else that moved which tab
    /// a pane shows leaves a running transition alone.
    static func resolution(selectionChanged: Bool, before: [UUID], after: [UUID], order: [UUID]) -> TabSwitchResolution {
        guard selectionChanged else { return .leaveRunning }
        let switches = paneSwitches(before: before, after: after, order: order)
        return switches.isEmpty ? .leaveRunning : .animate(switches)
    }

    /// Whether selecting `tabID` changes the tab any pane shows: false for
    /// reselecting a shown tab or focusing the other pane. Nil when `tabID`
    /// is in no pane, so the answer is unknown.
    static func selectionChangesShownTabs(selecting tabID: UUID, panes: [[UUID]], remembered: [UUID?], shown: [UUID]) -> Bool? {
        guard panes.contains(where: { $0.contains(tabID) }) else { return nil }
        return WorkTask.paneTabIDs(in: panes, selected: tabID, remembered: remembered) != shown
    }

    /// The panes whose shown tab selecting `tabID` changes. Nil when that
    /// is unknown: `tabID` is in no pane, or the panes don't line up.
    static func panesChanged(selecting tabID: UUID, panes: [[UUID]], remembered: [UUID?], shown: [UUID]) -> [Int]? {
        guard panes.contains(where: { $0.contains(tabID) }) else { return nil }
        let after = WorkTask.paneTabIDs(in: panes, selected: tabID, remembered: remembered)
        guard after.count == shown.count else { return nil }
        return zip(shown, after).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
    }
}

enum SwitchOverlayCoverage {
    /// Whether every area lies inside one of `covered`. Both are in the
    /// window content view's coordinates; a point of slack absorbs rounding.
    static func covers(_ covered: [CGRect], areas: [CGRect]) -> Bool {
        let slack = covered.map { $0.insetBy(dx: -1, dy: -1) }
        return !areas.isEmpty && areas.allSatisfy { area in slack.contains { $0.contains(area) } }
    }
}

enum TabSwitchResolution: Equatable {
    case animate([PaneSwitch])
    case leaveRunning
}

/// Numbers switch transitions so a switch can tell whether a newer one has
/// replaced it.
struct SwitchTransitionLedger {
    private(set) var current = 0

    mutating func begin() -> Int {
        current += 1
        return current
    }

    func isCurrent(_ token: Int) -> Bool { token == current }
}

/// The motion of a switch.
enum SwitchTransitionStyle {
    static let taskDuration: CFTimeInterval = 0.18
    static let tabDuration: CFTimeInterval = 0.15
    static let taskScale: CGFloat = 0.98
    static let tabOffset: CGFloat = 10

    static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    #if DEBUG
    /// `PLUME_SWITCH_TRANSITION=off` cuts straight to the new view, to time a
    /// switch without the transition.
    static let isEnabled = ProcessInfo.processInfo.environment["PLUME_SWITCH_TRANSITION"] != "off"
    #else
    static let isEnabled = true
    #endif

    /// Reduce Motion keeps only a quick crossfade.
    static func duration(_ base: CFTimeInterval) -> CFTimeInterval {
        (reducesMotion ? min(base, 0.12) : base) * slowFactor
    }

    #if DEBUG
    /// `PLUME_SWITCH_ANIMATION_SCALE` stretches every switch transition, so a
    /// recording can show the motion frame by frame.
    static let slowFactor: Double = ProcessInfo.processInfo.environment["PLUME_SWITCH_ANIMATION_SCALE"]
        .flatMap(Double.init).map { max(0.1, $0) } ?? 1
    #else
    static let slowFactor: Double = 1
    #endif
}

/// The offset a tab's content enters with. Its own observable, read only by
/// `TabEntranceOffset`, so a switch invalidates that modifier rather than
/// the whole tab content.
@Observable
final class TabEntrance {
    static let shared = TabEntrance()

    private(set) var offsets: [UUID: CGFloat] = [:]

    func place(_ tabID: UUID, at offset: CGFloat) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { offsets[tabID] = offset }
    }

    func settle(_ tabID: UUID, duration: CFTimeInterval) {
        guard offsets[tabID] != nil else { return }
        withAnimation(.smooth(duration: duration)) { offsets[tabID] = nil }
    }

    func reset() {
        guard !offsets.isEmpty else { return }
        offsets = [:]
    }
}

struct TabEntranceOffset: ViewModifier {
    let tabID: UUID

    func body(content: Content) -> some View {
        content.offset(x: TabEntrance.shared.offsets[tabID] ?? 0)
    }
}

/// Animates switching tasks and tabs from a snapshot of what was on screen.
///
/// The snapshot and its animation go to the render server before the switch
/// builds anything, so the motion starts on the click and runs while the
/// main thread builds the incoming view. An opaque backdrop under the
/// snapshot hides the outgoing view's live content until the incoming view
/// has committed its first frame; then the backdrop fades out over it.
/// Nothing here holds or unmounts a tab's view.
@MainActor
final class SwitchTransitionController {
    private static let controllers = NSMapTable<NSWindow, SwitchTransitionController>.weakToStrongObjects()

    static func controller(for window: NSWindow?) -> SwitchTransitionController? {
        guard let window else { return nil }
        if let existing = controllers.object(forKey: window) { return existing }
        let controller = SwitchTransitionController(window: window)
        controllers.setObject(controller, forKey: window)
        return controller
    }

    private weak var window: NSWindow?
    weak var detailAnchor: NSView?
    private var ledger = SwitchTransitionLedger()
    private var overlay: SwitchOverlayView?
    private weak var animatedDetailLayer: CALayer?
    private var enteringTabIDs: [UUID] = []
    /// Set from a task switch's start until its first frame commits, so the
    /// tab selection a notification makes alongside it doesn't start a
    /// second transition.
    private(set) var isTaskSwitchPending = false

    private init(window: NSWindow) {
        self.window = window
    }

    // MARK: Task switch

    func beginTaskSwitch() {
        guard SwitchTransitionStyle.isEnabled else { return }
        guard let anchor = detailAnchor, let contentView = window?.contentView,
              let rect = Self.visibleRect(of: anchor, in: contentView)
        else { return cancel() }
        let duration = SwitchTransitionStyle.duration(SwitchTransitionStyle.taskDuration)
        let reduced = SwitchTransitionStyle.reducesMotion
        let token: Int
        let overlay: SwitchOverlayView
        if let running = self.overlay, running.covers([rect]) {
            thaw()
            token = retarget(running)
            overlay = running
        } else {
            guard let snapshot = SwitchSnapshot.capture(rect, of: contentView) else { return cancel() }
            token = start()
            overlay = install(snapshot: snapshot, panes: [CGRect(origin: .zero, size: rect.size)], frame: rect, in: contentView)
            self.overlay = overlay
            for layer in overlay.snapshotLayers {
                Self.animateOut(layer, duration: duration, scale: reduced ? 1 : SwitchTransitionStyle.taskScale, offset: 0)
            }
        }
        isTaskSwitchPending = true
        CATransaction.flush()

        AfterCommit.perform { [weak self] in
            guard let self, self.ledger.isCurrent(token) else { return }
            self.isTaskSwitchPending = false
            if !reduced, let anchor = self.detailAnchor, let host = self.detailColumnView(of: anchor), let layer = host.layer {
                let center = contentView.convert(CGPoint(x: rect.midX, y: rect.midY), to: host)
                layer.add(Self.growIn(layer: layer, about: center, duration: duration), forKey: Self.growKey)
                self.animatedDetailLayer = layer
            }
            self.fadeBackdrops(of: overlay, duration: duration, token: token)
        }
    }

    // MARK: Tab switch

    private struct Freeze {
        let anchor: NSView
        let picture: Picture

        enum Picture {
            /// A still picture of the tab content covers it.
            case covered(snapshot: CGImage, frame: CGRect, cover: NSView)
            /// A transition is running, and its overlay carries the switch.
            case retargeting(SwitchOverlayView)
        }
    }

    private var frozen: Freeze?

    /// Covers the tab content with a still picture of it, from the moment a
    /// selection is about to change until `beginTabSwitch` or `thaw` decides
    /// what to animate. Whatever commits in between is hidden under it. The
    /// cover is provisional: a running transition carries on beneath it
    /// until `beginTabSwitch` replaces it.
    /// `areas` are the parts of the tab content, in `anchor`'s bounds, the
    /// selection is expected to change.
    func freezeTabContent(anchor: NSView, areas: [CGRect]) {
        guard SwitchTransitionStyle.isEnabled, !isTaskSwitchPending else { return }
        thaw()
        guard let contentView = window?.contentView else { return }
        if let overlay, overlay.covers(areas.map { anchor.convert($0, to: contentView) }) {
            // The window server may not have drawn the running transition's
            // latest frames yet, so a capture now can show an older tab.
            frozen = Freeze(anchor: anchor, picture: .retargeting(overlay))
            return
        }
        guard let frame = Self.visibleRect(of: anchor, in: contentView),
              let snapshot = SwitchSnapshot.capture(frame, of: contentView)
        else { return }
        let cover = install(snapshot: snapshot, panes: [CGRect(origin: .zero, size: frame.size)], frame: frame, in: contentView)
        frozen = Freeze(anchor: anchor, picture: .covered(snapshot: snapshot, frame: frame, cover: cover))
    }

    func thaw() {
        if case .covered(_, _, let cover) = frozen?.picture { cover.removeFromSuperview() }
        frozen = nil
    }

    /// Thaws only a freeze `anchor` made, so a departing anchor leaves a
    /// newer one's alone.
    func thaw(frozenBy anchor: NSView) {
        guard frozen?.anchor === anchor else { return }
        thaw()
    }

    /// `paneRects` are in the frozen anchor's bounds, indexed by pane.
    func beginTabSwitch(_ switches: [PaneSwitch], paneRects: [CGRect], anchor: NSView) {
        guard let frozen, frozen.anchor === anchor else { return }
        guard let contentView = window?.contentView else { return thaw() }
        thaw()
        let duration = SwitchTransitionStyle.duration(SwitchTransitionStyle.tabDuration)
        let reduced = SwitchTransitionStyle.reducesMotion
        let token: Int
        let overlay: SwitchOverlayView
        switch frozen.picture {
        case .retargeting(let running):
            guard running === self.overlay else { return }
            let changed = switches.compactMap { change -> CGRect? in
                paneRects.indices.contains(change.pane) ? anchor.convert(paneRects[change.pane], to: contentView) : nil
            }
            guard changed.count == switches.count, running.covers(changed) else { return cancel() }
            token = retarget(running)
            overlay = running
        case .covered(let snapshot, let frame, _):
            let local = switches.compactMap { change -> CGRect? in
                paneRects.indices.contains(change.pane) ? paneRects[change.pane] : nil
            }
            guard local.count == switches.count else { return cancel() }
            token = start()
            let panes = local.map { anchor.convert($0, to: contentView).offsetBy(dx: -frame.minX, dy: -frame.minY) }
            overlay = install(snapshot: snapshot, panes: panes, frame: frame, in: contentView)
            self.overlay = overlay
            for (layer, change) in zip(overlay.snapshotLayers, switches) {
                let offset = reduced ? 0 : -change.direction.sign * SwitchTransitionStyle.tabOffset
                Self.animateOut(layer, duration: duration, scale: 1, offset: offset)
            }
        }
        for change in switches where !reduced && change.direction != .none {
            TabEntrance.shared.place(change.incomingTabID, at: change.direction.sign * SwitchTransitionStyle.tabOffset)
            enteringTabIDs.append(change.incomingTabID)
        }
        CATransaction.flush()

        AfterCommit.perform { [weak self] in
            guard let self, self.ledger.isCurrent(token) else { return }
            for id in self.enteringTabIDs { TabEntrance.shared.settle(id, duration: duration) }
            self.enteringTabIDs = []
            self.fadeBackdrops(of: overlay, duration: duration, token: token)
        }
    }

    // MARK: Shared

    /// Ends any transition in flight and returns the new one's token. The
    /// caller has already captured the screen, so the outgoing overlay is
    /// part of its snapshot and removing it shows no jump.
    private func start() -> Int {
        cancel()
        return ledger.begin()
    }

    /// Carries a new switch on the running transition's overlay: its
    /// snapshot keeps leaving, and its backdrops hold where they are until
    /// the new switch's first frame commits.
    private func retarget(_ running: SwitchOverlayView) -> Int {
        let token = ledger.begin()
        running.holdBackdrops()
        if !enteringTabIDs.isEmpty {
            TabEntrance.shared.reset()
            enteringTabIDs = []
        }
        return token
    }

    func cancel() {
        _ = ledger.begin()
        thaw()
        overlay?.removeFromSuperview()
        overlay = nil
        animatedDetailLayer?.removeAnimation(forKey: Self.growKey)
        animatedDetailLayer = nil
        isTaskSwitchPending = false
        if !enteringTabIDs.isEmpty {
            TabEntrance.shared.reset()
            enteringTabIDs = []
        }
    }

    /// Stacks above a running transition's overlay.
    private func install(snapshot: CGImage, panes: [CGRect], frame: CGRect, in contentView: NSView) -> SwitchOverlayView {
        // SwiftUI's hosting view doesn't attach a foreign subview's layer, so
        // the overlay sits in the window's frame view, above the content.
        let host = contentView.superview ?? contentView
        let view = SwitchOverlayView(frame: contentView.convert(frame, to: host))
        view.coveredRects = panes.map { $0.offsetBy(dx: frame.minX, dy: frame.minY) }
        view.configure(snapshot: snapshot, panes: panes, backdrop: Self.backdropColor(for: contentView))
        host.addSubview(view, positioned: .above, relativeTo: host === contentView ? nil : (overlay ?? contentView))
        return view
    }

    private func fadeBackdrops(of overlay: SwitchOverlayView, duration: CFTimeInterval, token: Int) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak overlay] in
            MainActor.assumeIsolated {
                guard let self, self.ledger.isCurrent(token) else { return }
                overlay?.removeFromSuperview()
                if self.overlay === overlay { self.overlay = nil }
                self.animatedDetailLayer = nil
            }
        }
        for layer in overlay.backdropLayers {
            let fade = Self.spring("opacity", from: layer.opacity, to: 0, duration: duration)
            layer.opacity = 0
            layer.add(fade, forKey: "fade")
        }
        // The snapshot may still be leaving; the overlay goes when both end.
        let wait = CABasicAnimation(keyPath: "shadowOpacity")
        wait.fromValue = 0
        wait.toValue = 0
        wait.duration = max(duration, overlay.remainingOutDuration)
        overlay.layer?.add(wait, forKey: "lifetime")
        CATransaction.commit()
    }

    /// The detail column's own view: the split view item that holds
    /// `anchor`. The sidebar is another item of the same split view.
    private func detailColumnView(of anchor: NSView) -> NSView? {
        let contentView = window?.contentView
        var view: NSView? = anchor
        while let current = view, let parent = current.superview, parent !== contentView {
            if parent is NSSplitView { return current }
            view = parent
        }
        return nil
    }

    private static func visibleRect(of anchor: NSView, in contentView: NSView) -> CGRect? {
        guard anchor.window != nil, anchor.window?.isVisible == true,
              anchor.window?.occlusionState.contains(.visible) == true
        else { return nil }
        let rect = anchor.convert(anchor.bounds, to: contentView).intersection(contentView.bounds)
        return rect.width >= 1 && rect.height >= 1 ? rect.integral : nil
    }

    private static func backdropColor(for view: NSView) -> CGColor {
        let scheme: ColorScheme = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        if let color = ThemeChrome.background(for: scheme) { return NSColor(color).cgColor }
        var cg = NSColor.windowBackgroundColor.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance { cg = NSColor.windowBackgroundColor.cgColor }
        return cg
    }

    // MARK: Animations

    private static let growKey = "plume.switch.grow"

    private static func spring(_ keyPath: String, from: Any, to: Any, duration: CFTimeInterval) -> CABasicAnimation {
        let spring = CASpringAnimation(perceptualDuration: duration, bounce: 0)
        spring.keyPath = keyPath
        spring.fromValue = from
        spring.toValue = to
        spring.duration = spring.settlingDuration
        return spring
    }

    private static func animateOut(_ layer: CALayer, duration: CFTimeInterval, scale: CGFloat, offset: CGFloat) {
        var end = CATransform3DMakeScale(scale, scale, 1)
        end = CATransform3DConcat(end, CATransform3DMakeTranslation(offset, 0, 0))
        let move = spring("transform", from: NSValue(caTransform3D: CATransform3DIdentity), to: NSValue(caTransform3D: end), duration: duration)
        let fade = spring("opacity", from: 1, to: 0, duration: duration)
        layer.opacity = 0
        layer.transform = end
        layer.add(move, forKey: "move")
        layer.add(fade, forKey: "fade")
    }

    /// Scales from `taskScale` up to identity about `point`, in the layer's
    /// view's coordinates.
    private static func growIn(layer: CALayer, about point: CGPoint, duration: CFTimeInterval) -> CAAnimation {
        let anchor = CGPoint(
            x: layer.anchorPoint.x * layer.bounds.width,
            y: layer.anchorPoint.y * layer.bounds.height
        )
        let dx = point.x - anchor.x
        let dy = (layer.isGeometryFlipped ? point.y : layer.bounds.height - point.y) - anchor.y
        let scale = SwitchTransitionStyle.taskScale
        var start = CATransform3DMakeTranslation(-dx, -dy, 0)
        start = CATransform3DConcat(start, CATransform3DMakeScale(scale, scale, 1))
        start = CATransform3DConcat(start, CATransform3DMakeTranslation(dx, dy, 0))
        return spring("transform", from: NSValue(caTransform3D: start), to: NSValue(caTransform3D: CATransform3DIdentity), duration: duration)
    }
}

/// Holds a switch's snapshot above the window's content: per pane, an opaque
/// backdrop and the snapshot's slice of that pane.
final class SwitchOverlayView: NSView {
    private(set) var backdropLayers: [CALayer] = []
    private(set) var snapshotLayers: [CALayer] = []
    /// The panes' rects in the window content view's coordinates.
    var coveredRects: [CGRect] = []

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Whether a new switch can carry on this overlay: only if its panes
    /// hide every area the switch changes.
    func covers(_ areas: [CGRect]) -> Bool {
        SwitchOverlayCoverage.covers(coveredRects, areas: areas)
    }

    var remainingOutDuration: CFTimeInterval {
        snapshotLayers.compactMap { $0.animation(forKey: "fade") }
            .map { $0.beginTime + $0.duration - CACurrentMediaTime() }
            .max() ?? 0
    }

    /// Stops the backdrops' fade at the opacity it has reached.
    func holdBackdrops() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in backdropLayers {
            layer.opacity = layer.presentation()?.opacity ?? layer.opacity
            layer.removeAnimation(forKey: "fade")
        }
        CATransaction.commit()
    }

    func configure(snapshot: CGImage, panes: [CGRect], backdrop: CGColor) {
        guard let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = bounds.size
        for pane in panes {
            let backdropLayer = CALayer()
            backdropLayer.frame = pane
            backdropLayer.backgroundColor = backdrop
            root.addSublayer(backdropLayer)
            backdropLayers.append(backdropLayer)

            let clip = CALayer()
            clip.frame = pane
            clip.masksToBounds = true
            let image = CALayer()
            image.frame = clip.bounds
            image.contents = snapshot
            image.contentsGravity = .resize
            // The overlay is flipped; contentsRect counts from the image's top.
            image.contentsRect = CGRect(
                x: pane.minX / size.width, y: pane.minY / size.height,
                width: pane.width / size.width, height: pane.height / size.height
            )
            clip.addSublayer(image)
            root.addSublayer(clip)
            snapshotLayers.append(image)
        }
        CATransaction.commit()
    }
}

/// A picture of part of the window, as the window server last showed it.
///
/// The window server's copy includes the Metal-backed terminal surfaces,
/// which a drawing of the view tree leaves blank.
enum SwitchSnapshot {
    /// `rect` is in `contentView`'s coordinates.
    static func capture(_ rect: CGRect, of contentView: NSView) -> CGImage? {
        guard let window = contentView.window, isScreenShowing else { return nil }
        let start = CACurrentMediaTime()
        defer { record(ms: (CACurrentMediaTime() - start) * 1000) }
        let inWindow = contentView.convert(rect, to: nil)
        let onScreen = window.convertToScreen(inWindow)
        guard let primary = NSScreen.screens.first else { return nil }
        let global = CGRect(
            x: onScreen.minX, y: primary.frame.maxY - onScreen.maxY,
            width: onScreen.width, height: onScreen.height
        )
        guard let createImage, let image = createImage(global, includingWindow, UInt32(window.windowNumber), bestResolution)
        else { return nil }
        return Unmanaged<CGImage>.fromOpaque(image).takeRetainedValue()
    }

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?

    /// `CGWindowListCreateImage`, looked up through `RTLD_DEFAULT` (-2),
    /// which Swift doesn't import. The SDK hides the function in favor of
    /// ScreenCaptureKit, which needs a Screen Recording grant and takes tens
    /// of milliseconds; a process may capture its own windows with no grant.
    /// The C function type keeps the C calling convention, and a macOS
    /// without the symbol gets no transition rather than failing to launch.
    private static let createImage: CreateImage? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")
        .map { unsafeBitCast($0, to: CreateImage.self) }

    private nonisolated static let includingWindow: UInt32 = 1 << 3
    private nonisolated static let bestResolution: UInt32 = 1 << 3

    /// The window server hands back a blank picture while the display
    /// sleeps or the session is locked.
    private static var isScreenShowing: Bool {
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return false }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? Bool) != true
    }

    private static func record(ms: Double) {
        #if DEBUG
        Log.app.info("switch-snapshot \(ms, format: .fixed(precision: 2)) ms")
        #endif
    }
}

// MARK: - Hooks

/// Marks the detail column for task switches. Fills the column as a
/// background.
struct SwitchTransitionDetailAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ nsView: AnchorView, context: Context) {}

    final class AnchorView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            SwitchTransitionController.controller(for: window)?.detailAnchor = self
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Marks a task's tab content and starts a tab switch transition whenever
/// a selection changes a pane's shown tab, however it was selected.
///
/// Observation reports a change before it lands, without the new value. The
/// screen still shows the outgoing tab then, so the anchor freezes the tab
/// content under a snapshot at once, and decides which panes changed just
/// before the run loop commits.
struct TabSwitchTransitionAnchor: NSViewRepresentable {
    let task: WorkTask
    let layout: SplitLayout

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.paneXRanges = layout.panes.map { ($0.x, $0.width) }
        nsView.observe(task)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: ()) {
        nsView.releaseFreeze()
    }

    final class AnchorView: NSView {
        var paneXRanges: [(x: CGFloat, width: CGFloat)] = []
        private weak var task: WorkTask?
        private var trackingToken = 0
        private var before: [UUID] = []
        private var order: [UUID] = []
        private var isResolveScheduled = false
        private var selectionChanged = false
        /// The controller holding this anchor's freeze, which outlives a
        /// move out of its window.
        private weak var freezingController: SwitchTransitionController?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { releaseFreeze() }
            super.viewWillMove(toWindow: newWindow)
        }

        func observe(_ task: WorkTask) {
            guard task !== self.task else { return }
            self.task = task
            releaseFreeze()
            track()
        }

        func releaseFreeze() {
            freezingController?.thaw(frozenBy: self)
            freezingController = nil
        }

        private var controller: SwitchTransitionController? { SwitchTransitionController.controller(for: window) }

        /// Watches the selection to decide when to freeze, and the panes'
        /// tabs only to keep `before` current.
        private func track() {
            trackingToken += 1
            isResolveScheduled = false
            selectionChanged = false
            guard let task else { return }
            let token = trackingToken
            let panes = task.panes
            before = task.paneTabIDs(in: panes)
            order = panes.flatMap { $0 }.map(\.id)
            withObservationTracking {
                TabSwitchPlan.observeSelection(of: task)
            } onChange: { [weak self] in
                MainActor.assumeIsolated { self?.willChange(token, selection: true) }
            }
            withObservationTracking {
                _ = task.paneTabIDs
            } onChange: { [weak self] in
                MainActor.assumeIsolated { self?.willChange(token, selection: false) }
            }
        }

        private func willChange(_ token: Int, selection: Bool) {
            guard token == trackingToken else { return }
            if selection, !selectionChanged {
                selectionChanged = true
                if selectionMayChangeShownTabs(), let controller {
                    controller.freezeTabContent(anchor: self, areas: expectedChangedAreas())
                    freezingController = controller
                }
            }
            guard !isResolveScheduled else { return }
            isResolveScheduled = true
            BeforeCommit.perform { [weak self] in
                guard let self, token == self.trackingToken else { return }
                self.resolve()
            }
        }

        /// Runs while the selection's write is about to land, so the task
        /// still reads the outgoing selection.
        private func selectionMayChangeShownTabs() -> Bool {
            guard let task, let selection = TaskStore.selectionInProgress, selection.task == ObjectIdentifier(task)
            else { return true }
            let panes = task.panes
            return TabSwitchPlan.selectionChangesShownTabs(
                selecting: selection.tabID,
                panes: panes.map { $0.map(\.id) },
                remembered: task.paneSelectedTabIDs,
                shown: task.paneTabIDs(in: panes)
            ) ?? true
        }

        private var paneRects: [CGRect] {
            paneXRanges.map { CGRect(x: $0.x, y: 0, width: $0.width, height: bounds.height) }
        }

        /// The whole tab content when the selection's effect is unknown.
        private func expectedChangedAreas() -> [CGRect] {
            guard let task, let selection = TaskStore.selectionInProgress, selection.task == ObjectIdentifier(task)
            else { return [bounds] }
            let panes = task.panes
            let changed = TabSwitchPlan.panesChanged(
                selecting: selection.tabID,
                panes: panes.map { $0.map(\.id) },
                remembered: task.paneSelectedTabIDs,
                shown: task.paneTabIDs(in: panes)
            )
            let rects = paneRects
            guard let changed, !changed.isEmpty, changed.allSatisfy(rects.indices.contains) else { return [bounds] }
            return changed.map { rects[$0] }
        }

        private func resolve() {
            let frozenIn = freezingController
            freezingController = nil
            guard let task else {
                frozenIn?.thaw(frozenBy: self)
                return
            }
            let resolution = TabSwitchPlan.resolution(
                selectionChanged: selectionChanged, before: before, after: task.paneTabIDs, order: order
            )
            track()
            guard let frozenIn else { return }
            switch resolution {
            case .leaveRunning:
                frozenIn.thaw(frozenBy: self)
            case .animate(let switches):
                frozenIn.beginTabSwitch(switches, paneRects: paneRects, anchor: self)
            }
        }
    }
}

/// Runs work before the current main-thread turn commits its frame.
private enum BeforeCommit {
    static func perform(_ body: @escaping @MainActor () -> Void) {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 0) { _, _ in
            MainActor.assumeIsolated { body() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
