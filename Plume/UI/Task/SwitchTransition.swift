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

struct SwitchLoadingIndicator: NSViewRepresentable {
    static func makeSpinner() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.usesThreadedAnimation = true
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)
        spinner.sizeToFit()
        spinner.wantsLayer = true
        return spinner
    }

    func makeNSView(context: Context) -> NSProgressIndicator {
        let spinner = Self.makeSpinner()
        spinner.startAnimation(nil)
        return spinner
    }

    func updateNSView(_ spinner: NSProgressIndicator, context: Context) {}

    static func dismantleNSView(_ spinner: NSProgressIndicator, coordinator: ()) {
        spinner.stopAnimation(nil)
    }
}

/// The motion of a switch.
enum SwitchTransitionStyle {
    /// Each half of a switch, out and in.
    static let taskDuration: CFTimeInterval = 0.2
    static let tabDuration: CFTimeInterval = 0.12
    static let taskScale: CGFloat = 0.98
    /// The tab strip's and title's crossfade on a task switch: two thirds of
    /// the exit and grow-in together, so the chrome changes at the content's
    /// pace instead of popping ahead of it.
    static let chromeDuration: CFTimeInterval = 2 * taskDuration * 2 / 3
    static let tabOffset: CGFloat = 10

    static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    #if DEBUG
    /// `PLUME_SWITCH_TRANSITION=off` cuts straight to the new view, to time a
    /// switch without the transition.
    static let isEnabled = ProcessInfo.processInfo.environment["PLUME_SWITCH_TRANSITION"] != "off"
    #else
    static let isEnabled = true
    #endif

    #if DEBUG
    /// `PLUME_SWITCH_IGNORE_OCCLUSION=1` runs transitions in a window other
    /// windows cover, so an agent can time them in a scratch instance behind
    /// the user's own windows.
    static let ignoresOcclusion = ProcessInfo.processInfo.environment["PLUME_SWITCH_IGNORE_OCCLUSION"] == "1"
    #else
    static let ignoresOcclusion = false
    #endif

    #if DEBUG
    static let slowFactorDefaultsKey = "PlumeSwitchAnimationScale"
    #endif

    /// Reduce Motion keeps only a quick crossfade.
    static func duration(_ base: CFTimeInterval) -> CFTimeInterval {
        (reducesMotion ? min(base, 0.12) : base) * slowFactor
    }

    #if DEBUG
    /// `PLUME_SWITCH_READY_DELAY=<seconds>` holds back every switch's
    /// readiness, to show the loading indicator, or with a delay past
    /// `ContentReadiness.defaultTimeout`, the timeout.
    static let readyDelay: TimeInterval = ProcessInfo.processInfo.environment["PLUME_SWITCH_READY_DELAY"]
        .flatMap(TimeInterval.init) ?? 0
    #else
    static let readyDelay: TimeInterval = 0
    #endif

    #if DEBUG
    /// Settings ▸ Debug ▸ Switch animations, overridden by
    /// `PLUME_SWITCH_ANIMATION_SCALE`. Stretches every switch transition, so a
    /// recording can show the motion frame by frame.
    static var slowFactor: Double {
        let value = ProcessInfo.processInfo.environment["PLUME_SWITCH_ANIMATION_SCALE"].flatMap(Double.init)
            ?? UserDefaults.standard.double(forKey: slowFactorDefaultsKey)
        return value > 0 ? max(0.1, value) : 1
    }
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

    func settle(_ tabID: UUID, duration: CFTimeInterval, delay: CFTimeInterval = 0) {
        guard offsets[tabID] != nil else { return }
        withAnimation(SwitchEasing.entry.animation(duration: duration).delay(delay)) { offsets[tabID] = nil }
    }

    func reset() {
        guard !offsets.isEmpty else { return }
        offsets = [:]
    }

    func clear(_ tabIDs: [UUID]) {
        let placed = tabIDs.filter { offsets[$0] != nil }
        guard !placed.isEmpty else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { for id in placed { offsets[id] = nil } }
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
/// builds anything, so the outgoing view leaves on the click while the main
/// thread builds the incoming one. An opaque backdrop under the snapshot's
/// content band hides the live content until `ContentReadiness` reports the
/// incoming tabs ready, or gives up waiting; then the content enters and the
/// backdrop fades out over it. Chrome bands, such as the tab strip, have no
/// backdrop, so the old chrome crossfades with the new in place.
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

    /// Only wait for tabs that will mount their content.
    static func readinessTargets(of task: WorkTask?) -> [ContentReadiness.Target] {
        guard let task else { return [] }
        let panes = task.panes
        let shown = Set(TabVisibility.onScreen(task.paneTabIDs(in: panes), maximizedPane: TaskStore.maximizedPane(in: task)))
        return panes.joined().filter { shown.contains($0.id) }.compactMap(ContentReadiness.Target.init)
    }

    private weak var window: NSWindow?
    weak var detailAnchor: NSView?
    /// The tab strip's own view, which holds still while the column grows.
    weak var stripHost: NSView?
    /// The tab content of the task on screen, which scales; the rest of the
    /// detail column is chrome.
    private weak var contentAnchor: NSView?
    private var ledger = SwitchTransitionLedger()
    private var overlay: SwitchOverlayView?
    private weak var paneResize: PaneResize?
    private var enteringTabIDs: [UUID] = []
    /// Whether the incoming task's content grows in when it is revealed.
    private var entersByScale = false
    private var grownLayers: [CALayer] = []
    /// The column's scale where a retarget stopped its grow, which the next
    /// reveal grows on from.
    private var frozenGrowScale: CGFloat?
    private var reveal = SwitchReveal()
    private var readiness: ContentReadiness.Subscription?
    private var indicatorTimer: DispatchWorkItem?
    /// Set from a task switch's start until its first frame commits, so the
    /// tab selection a notification makes alongside it doesn't start a
    /// second transition.
    private(set) var isTaskSwitchPending = false

    private init(window: NSWindow) {
        self.window = window
    }

    func setContentAnchor(_ anchor: NSView) {
        contentAnchor = anchor
    }

    /// The tab content of the task on screen.
    var contentArea: NSView? { contentAnchor }

    func releaseContentAnchor(_ anchor: NSView) {
        if contentAnchor === anchor { contentAnchor = nil }
    }

    func coverPanes(for resize: PaneResize, plan: PaneResizePlan) -> SwitchOverlayView? {
        guard SwitchTransitionStyle.isEnabled, !isTaskSwitchPending, frozen == nil,
              let contentView = window?.contentView, let stripHost, let contentAnchor,
              let strip = Self.visibleRect(of: stripHost, in: contentView),
              let content = Self.visibleRect(of: contentAnchor, in: contentView)
        else { return nil }
        let rect = strip.union(content)
        guard let snapshot = SwitchSnapshot.capture(rect, of: contentView) else { return nil }
        if overlay != nil { cancel() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bands = plan.slices(in: rect.size, stripHeight: strip.height).map { SwitchBand(rect: $0, hasBackdrop: false) }
        let cover = install(snapshot: snapshot, bands: bands, frame: rect, covering: [rect], in: contentView)
        cover.layer?.masksToBounds = true
        if !plan.handsOffTab, plan.hasDepartingPane, let departing = cover.snapshotLayers.dropFirst().first {
            let backdrop = plan.snapshotOffset != 0 ? cover.layer : departing.superlayer
            backdrop?.backgroundColor = Self.backdropColor(for: contentView)
        }
        CATransaction.commit()
        CATransaction.flush()
        paneResize = resize
        return cover
    }

    func revealRestoredPane(_ rect: CGRect, under cover: SwitchOverlayView, motion: PaneResizeMotion, grows: Bool) {
        guard let contentView = window?.contentView else { return }
        let backdrop = CALayer()
        backdrop.frame = rect
        backdrop.backgroundColor = Self.backdropColor(for: contentView)
        cover.layer?.insertSublayer(backdrop, at: 0)
        motion.fade(backdrop)
        // Scaling the whole column would also move the adjacent Review pane.
        guard grows, let detailAnchor, detailAnchor.bounds.width <= cover.bounds.width + 1 else { return }
        cover.growCenter = cover.convert(CGPoint(x: rect.midX, y: rect.midY), to: contentView)
        _ = growDetailColumn(under: cover, from: SwitchTransitionStyle.taskScale, duration: motion.duration)
    }

    func endPaneResize(_ resize: PaneResize) {
        guard paneResize === resize else { return }
        paneResize = nil
        removeGrow()
    }

    // MARK: Task switch

    func beginTaskSwitch(revealing targets: [ContentReadiness.Target]) {
        guard SwitchTransitionStyle.isEnabled else { return }
        paneResize?.cancel()
        guard let anchor = detailAnchor, let contentView = window?.contentView,
              let rect = Self.visibleRect(of: anchor, in: contentView)
        else { return cancel() }
        let duration = SwitchTransitionStyle.duration(SwitchTransitionStyle.taskDuration)
        let reduced = SwitchTransitionStyle.reducesMotion
        let token: Int
        let overlay: SwitchOverlayView
        let title = captureTitle(in: contentView)
        var exitDuration: CFTimeInterval = 0
        // One transaction, so the snapshot, its exit and the title cover all
        // reach the screen in the same frame, ahead of the new selection.
        do {
            CATransaction.begin()
            defer { CATransaction.commit() }
            if let running = self.overlay, running.covers([rect]) {
                thaw()
                token = retarget(running, duration: duration, holdsChrome: true)
                overlay = running
            } else {
                guard let snapshot = SwitchSnapshot.capture(rect, of: contentView) else { return cancel() }
                token = start()
                let content = contentAnchor.flatMap { Self.visibleRect(of: $0, in: contentView) }
                let bands = SwitchBands.split(detail: rect, content: content).map {
                    SwitchBand(rect: $0.rect.offsetBy(dx: -rect.minX, dy: -rect.minY), hasBackdrop: $0.hasBackdrop)
                }
                overlay = install(snapshot: snapshot, bands: bands, frame: rect, covering: [rect], in: contentView)
                self.overlay = overlay
                exitDuration = duration
                for (layer, band) in zip(overlay.snapshotLayers, bands) where band.hasBackdrop {
                    Self.animateOut(layer, duration: duration, scale: reduced ? 1 : SwitchTransitionStyle.taskScale, offset: 0)
                }
                let grown = content ?? rect
                overlay.growCenter = CGPoint(x: grown.midX, y: grown.midY)
            }
            if let title { installTitleCover(title, in: contentView) }
        }
        entersByScale = !reduced
        isTaskSwitchPending = true
        CATransaction.flush()
        #if DEBUG
        SwitchLatencyProbe.mark("exitFlushed")
        #endif

        // The live chrome still shows the outgoing task until this turn
        // commits, so the old chrome crossfades only from then.
        AfterCommit.perform { [weak self, weak overlay] in
            guard let self, self.ledger.isCurrent(token) else { return }
            let chromeDuration = SwitchTransitionStyle.duration(SwitchTransitionStyle.chromeDuration)
            if let overlay {
                overlay.releaseChrome(duration: chromeDuration)
            }
            self.releaseTitleCover(duration: chromeDuration)
            CATransaction.flush()
            self.isTaskSwitchPending = false
            #if DEBUG
            SwitchLatencyProbe.mark("chromeReleased")
            #endif
        }
        awaitReveal(
            of: targets, overlay: overlay, duration: duration, token: token,
            minimumWait: SwitchReveal.taskMinimumWait(exitDuration: exitDuration)
        )
    }

    // MARK: Window title

    private var titleCover: NSView?

    private struct TitleCapture {
        let image: CGImage
        /// In the window content view's coordinates.
        let rect: CGRect
        let titlebar: NSView
    }

    /// A picture of the window title, which a task switch changes in the
    /// title bar, above the switch overlay. Nil where the title is drawn
    /// outside the window, as in full screen.
    private func captureTitle(in contentView: NSView) -> TitleCapture? {
        guard let window, !window.styleMask.contains(.fullScreen), window.titleVisibility == .visible,
              let host = contentView.superview,
              let field = Self.titleField(in: host, title: window.title), field.window === window,
              let titlebar = Self.ancestor(of: field, under: host)
        else { return nil }
        // Out to the title area's trailing edge, so a longer incoming title
        // stays hidden while the cover holds.
        let titleArea = Self.titleArea(containing: field, below: titlebar)
        let fieldRect = field.convert(field.bounds, to: contentView)
        let areaRect = titleArea.convert(titleArea.bounds, to: contentView)
        let rect = CGRect(x: fieldRect.minX, y: fieldRect.minY - 2, width: areaRect.maxX - fieldRect.minX, height: fieldRect.height + 4)
            .intersection(contentView.bounds).integral
        guard rect.width >= 1, rect.height >= 1, let image = SwitchSnapshot.capture(rect, of: contentView) else { return nil }
        return TitleCapture(image: image, rect: rect, titlebar: titlebar)
    }

    private static func titleField(in view: NSView, title: String) -> NSTextField? {
        if let field = view as? NSTextField, !field.isHiddenOrHasHiddenAncestor, !title.isEmpty, field.stringValue == title { return field }
        for sub in view.subviews where sub !== view.window?.contentView {
            if let found = titleField(in: sub, title: title) { return found }
        }
        return nil
    }

    private static func ancestor(of view: NSView, under host: NSView) -> NSView? {
        var current: NSView? = view
        while let candidate = current, candidate.superview !== host { current = candidate.superview }
        return current
    }

    /// The widest ancestor of `field` narrower than `titlebar`: the title's
    /// own area, not the whole title bar.
    private static func titleArea(containing field: NSView, below titlebar: NSView) -> NSView {
        var area: NSView = field
        var current = field.superview
        let toolbarWide = titlebar.bounds.width - 1
        while let view = current, view !== titlebar, view.bounds.width < toolbarWide {
            area = view
            current = view.superview
        }
        return area
    }

    private func installTitleCover(_ title: TitleCapture, in contentView: NSView) {
        titleCover?.removeFromSuperview()
        guard let host = contentView.superview, title.titlebar.superview === host else { return }
        let cover = PassThroughLayerView(frame: contentView.convert(title.rect, to: host))
        cover.layer?.contents = title.image
        cover.layer?.contentsGravity = .resize
        host.addSubview(cover, positioned: .above, relativeTo: title.titlebar)
        titleCover = cover
    }

    private func releaseTitleCover(duration: CFTimeInterval) {
        guard let cover = titleCover, let layer = cover.layer, layer.animation(forKey: "fade") == nil else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak cover] in
            MainActor.assumeIsolated {
                guard let cover else { return }
                cover.removeFromSuperview()
                if self?.titleCover === cover { self?.titleCover = nil }
            }
        }
        layer.opacity = 0
        layer.add(Self.fade(from: 1, to: 0, duration: duration), forKey: "fade")
        CATransaction.commit()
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
        // A split writes the selection after its snapshot is already in place.
        guard paneResize?.isPreparing != true else { return }
        paneResize?.cancel()
        #if DEBUG
        SwitchLatencyProbe.mark("frozen")
        #endif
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
        let whole = CGRect(origin: .zero, size: frame.size)
        let cover = install(
            snapshot: snapshot, bands: [SwitchBand(rect: whole, hasBackdrop: true)], frame: frame, covering: [frame], in: contentView
        )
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
    /// False when there was no freeze to animate from.
    @discardableResult
    func beginTabSwitch(_ switches: [PaneSwitch], paneRects: [CGRect], anchor: NSView, revealing targets: [ContentReadiness.Target]) -> Bool {
        guard let frozen, frozen.anchor === anchor else { return false }
        guard let contentView = window?.contentView else { thaw(); return false }
        thaw()
        let duration = SwitchTransitionStyle.duration(SwitchTransitionStyle.tabDuration)
        let reduced = SwitchTransitionStyle.reducesMotion
        let token: Int
        let overlay: SwitchOverlayView
        var exitDuration: CFTimeInterval = 0
        switch frozen.picture {
        case .retargeting(let running):
            guard running === self.overlay else { return false }
            let changed = switches.compactMap { change -> CGRect? in
                paneRects.indices.contains(change.pane) ? anchor.convert(paneRects[change.pane], to: contentView) : nil
            }
            guard changed.count == switches.count, running.covers(changed) else { cancel(); return false }
            token = retarget(running, duration: duration)
            overlay = running
        case .covered(let snapshot, let frame, _):
            let local = switches.compactMap { change -> CGRect? in
                paneRects.indices.contains(change.pane) ? paneRects[change.pane] : nil
            }
            guard local.count == switches.count else { cancel(); return false }
            token = start()
            let panes = local.map { anchor.convert($0, to: contentView) }
            let bands = panes.map { SwitchBand(rect: $0.offsetBy(dx: -frame.minX, dy: -frame.minY), hasBackdrop: true) }
            CATransaction.begin()
            overlay = install(snapshot: snapshot, bands: bands, frame: frame, covering: panes, in: contentView)
            self.overlay = overlay
            exitDuration = duration
            for (layer, change) in zip(overlay.snapshotLayers, switches) {
                let offset = reduced ? 0 : -change.direction.sign * SwitchTransitionStyle.tabOffset
                Self.animateOut(layer, duration: duration, scale: 1, offset: offset)
            }
            CATransaction.commit()
        }
        for change in switches where !reduced && change.direction != .none {
            TabEntrance.shared.place(change.incomingTabID, at: change.direction.sign * SwitchTransitionStyle.tabOffset)
            enteringTabIDs.append(change.incomingTabID)
        }
        CATransaction.flush()
        #if DEBUG
        SwitchLatencyProbe.mark("exitFlushed")
        #endif
        awaitReveal(of: targets, overlay: overlay, duration: duration, token: token, minimumWait: exitDuration)
        return true
    }

    // MARK: Reveal

    /// Reveals the incoming content once every target is ready, or once
    /// readiness gives up, and fades the indicator in if that takes long.
    private func awaitReveal(of targets: [ContentReadiness.Target], overlay: SwitchOverlayView, duration: CFTimeInterval, token: Int, minimumWait: CFTimeInterval = 0) {
        let targets = window.map { window in targets.map { $0.scoped(toWindow: ObjectIdentifier(window)) } } ?? targets
        let began = CACurrentMediaTime()
        #if DEBUG
        SwitchLatencyProbe.awaitReveal()
        #endif
        let indicator = DispatchWorkItem { [weak self, weak overlay] in
            guard let self, let overlay, self.ledger.isCurrent(token), self.reveal.indicatorDelayElapsed() else { return }
            overlay.showIndicator(duration: duration)
        }
        indicatorTimer = indicator
        DispatchQueue.main.asyncAfter(deadline: .now() + SwitchReveal.indicatorDelay * SwitchTransitionStyle.slowFactor, execute: indicator)
        let settle: @MainActor (ContentReadiness.Outcome) -> Void = { [weak self, weak overlay] outcome in
            guard let self, let overlay, self.ledger.isCurrent(token), self.reveal.contentSettled() else { return }
            self.readiness = nil
            self.indicatorTimer?.cancel()
            self.indicatorTimer = nil
            if outcome == .timedOut { Log.app.info("switch-reveal timed out waiting for content") }
            let wait = SwitchReveal.remainingExitWait(elapsed: CACurrentMediaTime() - began, minimum: minimumWait)
            guard wait > 0 else { return self.revealContent(of: overlay, duration: duration, token: token) }
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self, weak overlay] in
                guard let self, let overlay, self.ledger.isCurrent(token) else { return }
                self.revealContent(of: overlay, duration: duration, token: token)
            }
        }
        if targets.isEmpty {
            AfterCommit.perform { settle(.ready) }
        } else if SwitchTransitionStyle.readyDelay > 0 {
            let timeout = ContentReadiness.defaultTimeout
            let delay = SwitchTransitionStyle.readyDelay
            readiness = ContentReadiness.shared.whenReady(targets, timeout: timeout) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, min(delay, timeout) - 0.05)) {
                    settle(delay >= timeout ? .timedOut : .ready)
                }
            }
        } else {
            readiness = ContentReadiness.shared.whenReady(targets, settle)
        }
    }

    private func revealContent(of overlay: SwitchOverlayView, duration: CFTimeInterval, token: Int) {
        var growDuration: CFTimeInterval?
        if entersByScale || frozenGrowScale != nil {
            let scale = frozenGrowScale ?? SwitchTransitionStyle.taskScale
            entersByScale = false
            growDuration = growDetailColumn(under: overlay, from: scale, duration: duration)
        }
        for id in enteringTabIDs { TabEntrance.shared.settle(id, duration: duration) }
        enteringTabIDs = []
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak overlay] in
            MainActor.assumeIsolated {
                guard let self, self.ledger.isCurrent(token) else { return }
                overlay?.removeFromSuperview()
                if self.overlay === overlay { self.overlay = nil }
                self.grownLayers = []
                self.reveal.revealFinished()
                #if DEBUG
                SwitchLatencyProbe.noteRevealed()
                #endif
            }
        }
        for layer in overlay.backdropLayers + overlay.indicatorLayers {
            let fade = Self.fade(from: layer.presentation()?.opacity ?? layer.opacity, to: 0, duration: duration)
            layer.opacity = 0
            layer.add(fade, forKey: "fade")
        }
        // The snapshot may still be leaving; the overlay goes when both end.
        let wait = CABasicAnimation(keyPath: "shadowOpacity")
        wait.fromValue = 0
        wait.toValue = 0
        wait.duration = SwitchReveal.overlayLifetime(reveal: max(duration, growDuration ?? 0), remainingOut: overlay.remainingOutDuration)
        overlay.layer?.add(wait, forKey: "lifetime")
        CATransaction.commit()
    }

    /// Grows the detail column in on the render server. The column holds
    /// the tab strip too, so the strip's own layer shrinks back about the
    /// same point in the same transaction, and the two cancel out.
    /// Returns the grow's duration, or nil when the content can't grow.
    private func growDetailColumn(under overlay: SwitchOverlayView, from scale: CGFloat, duration: CFTimeInterval) -> CFTimeInterval? {
        guard let anchor = detailAnchor, let contentView = window?.contentView,
              let host = detailColumnView(of: anchor), let layer = host.layer
        else {
            removeGrow()
            return nil
        }
        let center = contentView.convert(overlay.growCenter, to: host)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resetGrownTransforms()
        let grow = Self.scaleIn(layer: layer, about: Self.layerPoint(center, in: host), from: scale, duration: duration)
        layer.add(grow, forKey: Self.growKey)
        grownLayers = [layer]
        if let stripView = stripHost, stripView.isDescendant(of: host), let strip = stripView.layer {
            let stripCenter = Self.layerPoint(host.convert(center, to: stripView), in: stripView)
            strip.add(Self.holdStill(layer: strip, about: stripCenter, against: scale, duration: duration), forKey: Self.growKey)
            grownLayers.append(strip)
        }
        CATransaction.commit()
        return grow.duration
    }

    private func removeGrow() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resetGrownTransforms()
        CATransaction.commit()
        grownLayers = []
    }

    private func resetGrownTransforms() {
        for layer in grownLayers {
            layer.removeAnimation(forKey: Self.growKey)
            layer.transform = CATransform3DIdentity
        }
        frozenGrowScale = nil
    }

    /// Holds the column, and the strip's inverse with it, where the grow has
    /// reached, so a retarget doesn't jump them while its content shows.
    private func freezeGrow() {
        guard let column = grownLayers.first, column.animation(forKey: Self.growKey) != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in grownLayers {
            layer.transform = layer.presentation()?.transform ?? layer.transform
            layer.removeAnimation(forKey: Self.growKey)
        }
        CATransaction.commit()
        frozenGrowScale = column.transform.m11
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

    // MARK: Shared

    /// Ends any transition in flight and returns the new one's token. The
    /// caller has already captured the screen, so the outgoing overlay is
    /// part of its snapshot and removing it shows no jump.
    private func start() -> Int {
        cancel()
        reveal = SwitchReveal()
        return ledger.begin()
    }

    /// Carries a new switch on the running transition's overlay: its
    /// snapshot keeps leaving, and content it had begun to reveal fades back
    /// under its backdrops, held where its grow had reached, until the new
    /// switch's content is ready.
    /// A task switch holds the chrome until its new chrome commits.
    private func retarget(_ running: SwitchOverlayView, duration: CFTimeInterval, holdsChrome: Bool = false) -> Int {
        let token = ledger.begin()
        readiness?.cancel()
        readiness = nil
        indicatorTimer?.cancel()
        indicatorTimer = nil
        reveal.retarget()
        running.coverAgain(duration: duration)
        freezeGrow()
        let leftEntering = enteringTabIDs
        enteringTabIDs = []
        // Under the opaque backdrop again, a frozen grow or entrance has
        // nothing left to show, and a later switch's own entrance stays.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self else { return }
            TabEntrance.shared.clear(leftEntering.filter { !self.enteringTabIDs.contains($0) })
            if self.ledger.isCurrent(token), self.frozenGrowScale != nil { self.removeGrow() }
        }
        if holdsChrome { running.holdChrome() }
        return token
    }

    func cancel() {
        _ = ledger.begin()
        thaw()
        if titleCover?.layer?.animation(forKey: "fade") == nil {
            titleCover?.removeFromSuperview()
            titleCover = nil
        }
        overlay?.removeFromSuperview()
        overlay = nil
        readiness?.cancel()
        readiness = nil
        indicatorTimer?.cancel()
        indicatorTimer = nil
        isTaskSwitchPending = false
        if !enteringTabIDs.isEmpty {
            TabEntrance.shared.reset()
            enteringTabIDs = []
        }
        entersByScale = false
        removeGrow()
        #if DEBUG
        SwitchLatencyProbe.noteRevealed()
        #endif
    }

    /// Stacks above a running transition's overlay. `bands` are in the
    /// overlay's own coordinates; `covering` is what a later switch may
    /// carry on it, in the content view's.
    private func install(
        snapshot: CGImage, bands: [SwitchBand], frame: CGRect, covering: [CGRect], in contentView: NSView
    ) -> SwitchOverlayView {
        // SwiftUI's hosting view doesn't attach a foreign subview's layer, so
        // the overlay sits in the window's frame view, above the content.
        let host = contentView.superview ?? contentView
        let view = SwitchOverlayView(frame: contentView.convert(frame, to: host))
        view.coveredRects = covering
        view.configure(snapshot: snapshot, bands: bands, backdrop: Self.backdropColor(for: contentView))
        host.addSubview(view, positioned: .above, relativeTo: host === contentView ? nil : (overlay ?? contentView))
        return view
    }

    private static func visibleRect(of anchor: NSView, in contentView: NSView) -> CGRect? {
        guard anchor.window != nil, anchor.window?.isVisible == true,
              SwitchTransitionStyle.ignoresOcclusion || anchor.window?.occlusionState.contains(.visible) == true
        else { return nil }
        let rect = anchor.convert(anchor.bounds, to: contentView).intersection(contentView.bounds)
        return rect.width >= 1 && rect.height >= 1 ? rect.integral : nil
    }

    static func backdropColor(for view: NSView) -> CGColor {
        let scheme: ColorScheme = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        if let color = ThemeChrome.background(for: scheme) { return NSColor(color).cgColor }
        var cg = NSColor.windowBackgroundColor.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance { cg = NSColor.windowBackgroundColor.cgColor }
        return cg
    }

    // MARK: Animations

    private static let growKey = "plume.switch.grow"

    static func fade(from: Any, to: Any, duration: CFTimeInterval) -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = duration
        fade.timingFunction = SwitchEasing.fade.timingFunction
        return fade
    }

    /// `point`, in `view`'s coordinates, in its layer's. A layer's transform
    /// counts y up from the bottom where an odd number of the layer and its
    /// ancestors flip geometry, and down from the top otherwise, whichever
    /// way the view counts.
    private static func layerPoint(_ point: CGPoint, in view: NSView) -> CGPoint {
        var flips = 0
        var current = view.layer
        while let layer = current {
            if layer.isGeometryFlipped { flips += 1 }
            current = layer.superlayer
        }
        let fromTop = view.isFlipped ? point.y : view.bounds.height - point.y
        return CGPoint(x: point.x, y: flips.isMultiple(of: 2) ? fromTop : view.bounds.height - fromTop)
    }

    /// Scales from `scale` to identity about `point`, in the layer's own
    /// coordinates.
    private static func scaleIn(layer: CALayer, about point: CGPoint, from scale: CGFloat, duration: CFTimeInterval) -> CAAnimation {
        transform(from: scaled(scale, about: point, in: layer), to: CATransform3DIdentity, duration: duration, curve: SwitchEasing.entry)
    }

    /// Undoes an ancestor's `scaleIn` from `scale` at every step, so the
    /// layer holds still. Interpolating `1 / scale` directly would drift by
    /// a fraction of a point mid-way.
    private static func holdStill(layer: CALayer, about point: CGPoint, against scale: CGFloat, duration: CFTimeInterval) -> CAAnimation {
        let steps = 30
        let hold = CAKeyframeAnimation(keyPath: "transform")
        hold.values = (0...steps).map { step in
            let progress = CGFloat(step) / CGFloat(steps)
            return NSValue(caTransform3D: scaled(1 / (scale + (1 - scale) * progress), about: point, in: layer))
        }
        hold.duration = duration
        hold.timingFunction = SwitchEasing.entry.timingFunction
        return hold
    }

    private static func scaled(_ scale: CGFloat, about point: CGPoint, in layer: CALayer) -> CATransform3D {
        let dx = point.x - layer.anchorPoint.x * layer.bounds.width
        let dy = point.y - layer.anchorPoint.y * layer.bounds.height
        var transform = CATransform3DMakeTranslation(-dx, -dy, 0)
        transform = CATransform3DConcat(transform, CATransform3DMakeScale(scale, scale, 1))
        return CATransform3DConcat(transform, CATransform3DMakeTranslation(dx, dy, 0))
    }

    static func transform(from: CATransform3D, to: CATransform3D, duration: CFTimeInterval, curve: SwitchEasing.Curve) -> CABasicAnimation {
        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = NSValue(caTransform3D: from)
        move.toValue = NSValue(caTransform3D: to)
        move.duration = duration
        move.timingFunction = curve.timingFunction
        return move
    }

    private static func animateOut(_ layer: CALayer, duration: CFTimeInterval, scale: CGFloat, offset: CGFloat) {
        var end = CATransform3DMakeScale(scale, scale, 1)
        end = CATransform3DConcat(end, CATransform3DMakeTranslation(offset, 0, 0))
        let move = transform(from: CATransform3DIdentity, to: end, duration: duration, curve: SwitchEasing.exit)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0
        layer.transform = end
        layer.add(move, forKey: "move")
        layer.add(fade(from: 1, to: 0, duration: duration), forKey: "fade")
        CATransaction.commit()
    }
}

/// Holds a switch's snapshot above the window's content: per band, an opaque
/// backdrop if it has one, and the snapshot's slice of that band.
final class SwitchOverlayView: NSView {
    private(set) var backdropLayers: [CALayer] = []
    private(set) var snapshotLayers: [CALayer] = []
    private var bands: [SwitchBand] = []
    private var indicators: [NSProgressIndicator] = []
    /// Where the incoming content grows from, in the content view's coordinates.
    var growCenter: CGPoint = .zero
    /// What a later switch may carry on this overlay, in the window content
    /// view's coordinates.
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

    /// Whether a new switch can carry on this overlay: only if it hides
    /// every area the switch changes.
    func covers(_ areas: [CGRect]) -> Bool {
        SwitchOverlayCoverage.covers(coveredRects, areas: areas)
    }

    var remainingOutDuration: CFTimeInterval {
        snapshotLayers.compactMap { $0.animation(forKey: "fade") }
            .map { $0.beginTime + $0.duration - CACurrentMediaTime() }
            .max() ?? 0
    }

    var indicatorLayers: [CALayer] { indicators.compactMap(\.layer) }

    private var hasChrome: Bool { bands.contains { !$0.hasBackdrop } }

    private var chromeSlices: [CALayer] {
        zip(snapshotLayers, bands).filter { !$0.1.hasBackdrop }.map(\.0)
    }

    /// Whether the chrome still shows the outgoing task in full, waiting
    /// for the incoming chrome to commit beneath it.
    private var isChromeHeld = true

    func holdChrome() {
        isChromeHeld = true
    }

    /// Crossfades the old chrome with the live chrome beneath it.
    func releaseChrome(duration: CFTimeInterval) {
        guard isChromeHeld else { return }
        isChromeHeld = false
        fadeOut(chromeSlices.filter { $0.opacity > 0 }, duration: duration)
    }

    private func fadeOut(_ layers: [CALayer], duration: CFTimeInterval) {
        guard !layers.isEmpty else { return }
        CATransaction.begin()
        for layer in layers {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = 0
            fade.duration = duration
            fade.timingFunction = SwitchEasing.fade.timingFunction
            layer.opacity = 0
            layer.add(fade, forKey: "fade")
        }
        CATransaction.commit()
    }

    private func contentsRect(of rect: CGRect) -> CGRect {
        let size = bounds.size
        // The overlay is flipped; contentsRect counts from the image's top.
        return CGRect(
            x: rect.minX / size.width, y: rect.minY / size.height,
            width: rect.width / size.width, height: rect.height / size.height
        )
    }

    /// Brings the backdrops back to opaque from wherever their fade reached.
    func coverAgain(duration: CFTimeInterval) {
        CATransaction.begin()
        for layer in backdropLayers {
            let current = layer.presentation()?.opacity ?? layer.opacity
            layer.removeAnimation(forKey: "fade")
            layer.opacity = 1
            if current < 1 {
                layer.add(SwitchTransitionController.fade(from: current, to: 1, duration: duration), forKey: "fade")
            }
        }
        CATransaction.commit()
    }

    /// A small spinner centered on each backdrop. It spins on its own
    /// thread, so a busy main thread doesn't stop it.
    func showIndicator(duration: CFTimeInterval) {
        if indicators.isEmpty {
            for band in backdropLayers.map(\.frame) {
                let spinner = SwitchLoadingIndicator.makeSpinner()
                spinner.frame.origin = CGPoint(x: band.midX - spinner.frame.width / 2, y: band.midY - spinner.frame.height / 2)
                addSubview(spinner)
                spinner.startAnimation(nil)
                indicators.append(spinner)
            }
        }
        CATransaction.begin()
        for layer in indicatorLayers {
            let current = layer.presentation()?.opacity ?? 0
            layer.opacity = 1
            layer.add(SwitchTransitionController.fade(from: current, to: 1, duration: duration), forKey: "fade")
        }
        CATransaction.commit()
    }

    override func removeFromSuperview() {
        indicators.forEach { $0.stopAnimation(nil) }
        super.removeFromSuperview()
    }

    private var snapshot: CGImage?

    /// The focus bar follows the pane edge independently of the content
    /// anchor. Cover the captured bar before any slice moves or shrinks.
    func isolatePanePictures(in root: CALayer, replacingBarAt y: CGFloat?) -> CALayer {
        let pictures = CALayer()
        pictures.frame = root.bounds
        pictures.backgroundColor = root.backgroundColor
        root.backgroundColor = nil
        root.addSublayer(pictures)
        for image in snapshotLayers {
            guard let clip = image.superlayer else { continue }
            pictures.addSublayer(clip)
            if let y, y < clip.frame.maxY, y + PaneFocusBar.height > clip.frame.minY {
                let patch = CALayer()
                patch.frame = CGRect(x: 0, y: y - clip.frame.minY, width: image.bounds.width, height: PaneFocusBar.height)
                patch.backgroundColor = SwitchTransitionController.backdropColor(for: self)
                image.addSublayer(patch)
            }
        }
        return pictures
    }

    func configure(snapshot: CGImage, bands: [SwitchBand], backdrop: CGColor) {
        guard let root = layer else { return }
        self.bands = bands
        self.snapshot = snapshot
        isChromeHeld = hasChrome
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for band in bands {
            let pane = band.rect
            if band.hasBackdrop {
                let backdropLayer = CALayer()
                backdropLayer.frame = pane
                backdropLayer.backgroundColor = backdrop
                root.addSublayer(backdropLayer)
                backdropLayers.append(backdropLayer)
            }

            let clip = CALayer()
            clip.frame = pane
            clip.masksToBounds = true
            let image = CALayer()
            image.frame = clip.bounds
            image.contents = snapshot
            image.contentsGravity = .resize
            image.contentsRect = contentsRect(of: pane)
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

/// Hosts the tab strip in its own `NSHostingView`, so it has a layer a task
/// switch can hold still while the detail column grows around it. A fresh
/// hosting view inherits no environment, so this forwards all of it.
struct SwitchStripHost<Content: View>: NSViewRepresentable {
    @Environment(\.self) private var environment
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> HostView {
        let view = HostView(rootView: Root(content: content, environment: environment))
        view.sizingOptions = [.intrinsicContentSize]
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.rootView = Root(content: content, environment: environment)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: HostView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }

    struct Root: View {
        let content: Content
        let environment: EnvironmentValues

        var body: some View {
            content.environment(\.self, environment)
        }
    }

    final class HostView: NSHostingView<Root> {

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            SwitchTransitionController.controller(for: window)?.stripHost = self
        }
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
    let prepareRestore: () -> Void

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        nsView.paneXRanges = layout.panes.map { ($0.x, $0.width) }
        nsView.prepareRestore = layout.maximizedPane == nil ? nil : prepareRestore
        nsView.observe(task)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: ()) {
        nsView.releaseFreeze()
    }

    final class AnchorView: NSView {
        var paneXRanges: [(x: CGFloat, width: CGFloat)] = []
        var prepareRestore: (() -> Void)?
        private weak var task: WorkTask?
        private var trackingToken = 0
        private var before: [UUID] = []
        private var order: [UUID] = []
        private var isResolveScheduled = false
        private var selectionChanged = false
        /// The switch started when the selection began to change, before the
        /// turn's view updates, and the controller running it.
        private var predicted: (switches: [PaneSwitch], controller: SwitchTransitionController)?
        /// The controller holding this anchor's freeze, which outlives a
        /// move out of its window.
        private weak var freezingController: SwitchTransitionController?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window {
                releaseFreeze()
                controller?.releaseContentAnchor(self)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            controller?.setContentAnchor(self)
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
            predicted = nil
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
                if let window, let selecting = TaskStore.selectionInProgress, selecting.tabID != task?.selectedTabID {
                    SwitchKeyGuard.forWindow(window).begin(contentArea: self)
                }
                // Selecting a hidden tab restores the split before changing selection.
                if let task, let prepareRestore, TaskStore.maximizedPane(in: task) == nil {
                    prepareRestore()
                } else if selectionMayChangeShownTabs(), let controller {
                    controller.freezeTabContent(anchor: self, areas: expectedChangedAreas())
                    freezingController = controller
                    beginPredictedSwitch(in: controller)
                }
            }
            guard !isResolveScheduled else { return }
            isResolveScheduled = true
            BeforeCommit.perform { [weak self] in
                guard let self, token == self.trackingToken else { return }
                self.resolve()
            }
        }

        /// Starts the exit from the selection being written, so it reaches the
        /// screen before the turn builds the incoming tab, and holds the tab
        /// content on the outgoing tabs until the frame that moves the strip's
        /// selection has committed.
        private func beginPredictedSwitch(in controller: SwitchTransitionController) {
            guard let task, let selection = TaskStore.selectionInProgress, selection.task == ObjectIdentifier(task) else { return }
            let panes = task.panes
            let after = WorkTask.paneTabIDs(
                in: panes.map { $0.map(\.id) }, selected: selection.tabID, remembered: task.paneSelectedTabIDs
            )
            guard case .animate(let switches) = TabSwitchPlan.resolution(
                selectionChanged: true, before: before, after: after, order: order
            ) else { return }
            freezingController = nil
            guard controller.beginTabSwitch(switches, paneRects: paneRects, anchor: self, revealing: targets(of: switches, in: task))
            else { return }
            predicted = (switches, controller)
            TabContentHold.shared.hold(before, for: task.id)
        }

        private func targets(of switches: [PaneSwitch], in task: WorkTask) -> [ContentReadiness.Target] {
            let incoming = Set(switches.map(\.incomingTabID))
            return task.tabs.filter { incoming.contains($0.id) }.compactMap(ContentReadiness.Target.init)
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
            let started = predicted
            track()
            if let started {
                if resolution != .animate(started.switches) { started.controller.cancel() }
                return
            }
            guard let frozenIn else { return }
            switch resolution {
            case .leaveRunning:
                frozenIn.thaw(frozenBy: self)
            case .animate(let switches):
                frozenIn.beginTabSwitch(switches, paneRects: paneRects, anchor: self, revealing: targets(of: switches, in: task))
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

/// A layer-backed view that hit-tests through to the views beneath.
final class PassThroughLayerView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
