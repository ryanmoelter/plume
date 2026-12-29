import AppKit
import QuartzCore
import SwiftUI

struct PaneFocusBar {
    static let height: CGFloat = 2
    static let opacity = 0.7

    let trailing: Bool
    let startWidth: CGFloat
    let endWidth: CGFloat

    init(plan: PaneResizePlan, width: CGFloat, focusedPane: Int) {
        let focus = plan.restoring ? focusedPane : plan.pane
        trailing = focus == 1
        if focus != plan.pane {
            startWidth = 0
            endWidth = max(0, width - plan.narrow.width - SplitLayout.dividerWidth)
        } else {
            startWidth = plan.restoring ? width : plan.narrow.width
            endWidth = plan.restoring ? plan.narrow.width : width
        }
    }
}

struct PaneResizePlan: Equatable {
    struct State: Equatable {
        var panes: TaskStore.PaneSelection
        var layout: SplitLayout
        let height: CGFloat
        var chatTabIDs: [UUID] = []
    }

    let pane: Int
    let restoring: Bool
    let closing: Bool
    let handsOffTab: Bool
    let enteringTabs: [UUID]
    let narrow: SplitLayout.Pane
    let reduceMotion: Bool
    let centersChat: Bool
    let snapshotOffset: CGFloat

    init?(from old: State, to new: State, reduceMotion: Bool, retaining retainedPane: Int? = nil) {
        guard old.panes.taskID == new.panes.taskID,
              old.layout.width == new.layout.width, old.height == new.height,
              old.layout.isSplit != new.layout.isSplit
        else { return nil }
        let split = new.layout.isSplit ? new : old
        let full = new.layout.isSplit ? old : new
        let index = full.layout.maximizedPane ?? 0
        guard split.panes.shown.count == 2, full.panes.shown.count == full.layout.panes.count,
              full.panes.shown.indices.contains(index)
        else { return nil }
        // Splitting a parent can replace its selected child in both strips.
        // In that case unfold from the leading edge.
        let retained = split.panes.shown.firstIndex(of: full.panes.shown[index])
        guard retained != nil || old.layout.panes.count == 1 else { return nil }
        let pane = retainedPane ?? retained ?? 0
        guard split.layout.panes.indices.contains(pane),
              full.layout.maximizedPane == nil || (index == pane && retained == pane)
        else { return nil }
        // The pane staying put can change tabs while the selected tab moves.
        handsOffTab = retained != nil && retained != pane
        if full.layout.maximizedPane != nil {
            enteringTabs = []
        } else if handsOffTab {
            enteringTabs = new.panes.shown
        } else {
            enteringTabs = new.layout.isSplit ? [split.panes.shown[1 - pane]] : []
        }
        self.pane = pane
        restoring = new.layout.isSplit
        closing = !restoring && full.layout.maximizedPane == nil
        narrow = split.layout.panes[pane]
        self.reduceMotion = reduceMotion
        let outgoing = new.layout.isSplit ? full.panes.shown[index] : split.panes.shown[pane]
        centersChat = !reduceMotion && old.chatTabIDs.contains(outgoing)
        // Height stays fixed. Only the horizontal coordinate of the chat's
        // bottom center or the terminal's top left changes.
        let anchor = narrow.x + (centersChat ? (narrow.width - old.layout.width) / 2 : 0)
        snapshotOffset = reduceMotion ? 0 : (restoring ? anchor : -anchor)
    }

    var entryOffset: CGFloat {
        guard !reduceMotion, !enteringTabs.isEmpty else { return 0 }
        return (restoring == (pane == 0) ? -1 : 1) * SwitchTransitionStyle.tabOffset
    }

    var stripOffset: CGFloat { reduceMotion ? 0 : (restoring ? narrow.x : -narrow.x) }
    var hasDepartingPane: Bool { !restoring && !reduceMotion }

    /// Let the two pictures approach alignment before they overlap.
    var delaysFade: Bool { !reduceMotion && (restoring || snapshotOffset != 0) }

    func otherPane(in size: CGSize) -> CGRect {
        CGRect(origin: .zero, size: size).divided(atDistance: narrow.width, from: pane == 0 ? .minXEdge : .maxXEdge).remainder
    }

    /// The retained content comes first. Its strip, when separate, draws
    /// above the departing pane as it crosses the divider.
    func slices(in size: CGSize, stripHeight: CGFloat) -> [CGRect] {
        let whole = CGRect(origin: .zero, size: size)
        let kept = hasDepartingPane ? CGRect(x: narrow.x, y: 0, width: narrow.width, height: size.height) : whole
        let separatesStrip = centersChat || (handsOffTab && !reduceMotion)
        let (strip, content) = whole.divided(atDistance: separatesStrip ? stripHeight : 0, from: .minYEdge)
        var slices = [content.intersection(kept)]
        if hasDepartingPane {
            let other = otherPane(in: size)
            slices.append(handsOffTab ? content.intersection(other) : other)
        }
        if separatesStrip { slices.append(handsOffTab ? strip : strip.intersection(kept)) }
        return slices
    }

    /// The moving edge covers the departing pane or reveals the restored one.
    /// Restoring the right pane already carries the image past the right edge.
    func wipeOffset(width: CGFloat) -> CGFloat {
        // On restore the window clips one side. Moving the mask the same
        // distance inside the snapshot clips the other side equally.
        if centersChat { return snapshotOffset }
        guard !reduceMotion, !restoring || pane == 0 else { return 0 }
        return (width - narrow.width) * (restoring || pane == 1 ? -1 : 1)
    }
}

/// Only the snapshot changes its crop. The live views lay out at their
/// destination widths, including while a restored chat mounts its rows.
@Observable
final class PaneResize {
    @ObservationIgnored weak var controller: SwitchTransitionController?
    @ObservationIgnored private var cover: SwitchOverlayView?
    @ObservationIgnored private var readiness: ContentReadiness.Subscription?
    @ObservationIgnored private var placedTabs: [UUID] = []
    @ObservationIgnored private var pending: PaneResizePlan?
    var isPreparing: Bool { pending != nil }
    private(set) var isRestoringFocusBar = false
    private(set) var isCovering = false

    /// Flush the cover before a visibility change can clear a terminal surface.
    func prepare(from old: PaneResizePlan.State, to layout: SplitLayout, reduceMotion: Bool) {
        var new = old
        new.layout = layout
        prepare(from: old, to: new, reduceMotion: reduceMotion)
    }

    func prepare(from old: PaneResizePlan.State, to new: PaneResizePlan.State, reduceMotion: Bool, retaining pane: Int? = nil) {
        guard cover == nil else { return cancel() }
        guard let plan = PaneResizePlan(from: old, to: new, reduceMotion: reduceMotion, retaining: pane),
              let cover = controller?.coverPanes(for: self, plan: plan)
        else { return }
        self.cover = cover
        isCovering = true
        pending = plan
        if plan.entryOffset != 0 {
            placedTabs = plan.enteringTabs
            for tab in placedTabs { TabEntrance.shared.place(tab, at: plan.entryOffset) }
        }
        isRestoringFocusBar = plan.restoring && !reduceMotion
        AfterCommit.perform { [weak self, weak cover] in
            guard let self, self.cover === cover, self.pending != nil else { return }
            self.cancel()
        }
    }

    func update(from old: PaneResizePlan.State, to new: PaneResizePlan.State, task: WorkTask, reduceMotion: Bool, tint: Color) {
        guard let cover, let plan = pending, let window = cover.window,
              plan == PaneResizePlan(from: old, to: new, reduceMotion: reduceMotion, retaining: plan.pane)
        else { return cancel() }
        pending = nil
        let targets = SwitchTransitionController.readinessTargets(of: task).map { $0.scoped(toWindow: ObjectIdentifier(window)) }
        readiness = ContentReadiness.shared.whenReady(targets) { [weak self, weak cover] _ in
            guard let self, let cover, self.cover === cover else { return }
            let bar = PaneFocusBar(plan: plan, width: cover.bounds.width, focusedPane: task.focusedPane)
            self.animate(cover, plan: plan, bar: bar, tint: tint)
        }
    }

    func cancel() {
        guard let cover else { return }
        TabEntrance.shared.clear(placedTabs)
        placedTabs = []
        readiness?.cancel()
        readiness = nil
        cover.removeFromSuperview()
        self.cover = nil
        isCovering = false
        pending = nil
        isRestoringFocusBar = false
        controller?.endPaneResize(self)
    }

    private func animate(_ cover: SwitchOverlayView, plan: PaneResizePlan, bar: PaneFocusBar, tint: Color) {
        guard let kept = cover.snapshotLayers.first, let root = cover.layer else { return cancel() }
        let motion = PaneResizeMotion(closing: plan.closing && !plan.reduceMotion, handoff: plan.handsOffTab)
        for (index, tab) in placedTabs.enumerated() {
            let replacingSource = plan.restoring && plan.handsOffTab && index == plan.pane
            TabEntrance.shared.settle(tab, duration: motion.crossfade, delay: replacingSource ? 0 : motion.entryDelay)
        }
        placedTabs = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var pictures = root
        if !plan.reduceMotion, let content = controller?.contentArea {
            let y = content.convert(content.bounds, to: cover).minY
            pictures = cover.isolatePanePictures(in: root, replacingBarAt: plan.restoring || plan.handsOffTab ? nil : y)
            motion.focusBar(bar, at: y, in: root, tint: tint, restoring: plan.restoring)
        }
        if plan.handsOffTab {
            motion.handoff(plan, in: cover, pictures: pictures)
        } else {
            let departing = plan.hasDepartingPane ? cover.snapshotLayers[1] : nil
            if let departing {
                motion.exit(departing)
            } else if plan.restoring && !plan.reduceMotion {
                controller?.revealRestoredPane(plan.otherPane(in: cover.bounds.size), under: cover, motion: motion, grows: plan.enteringTabs.isEmpty)
            }
            motion.wipe(departing ?? kept, by: plan.wipeOffset(width: cover.bounds.width))
            if plan.centersChat, let strip = cover.snapshotLayers.last, let clip = strip.superlayer {
                if plan.restoring && plan.pane == 0 {
                    motion.wipe(strip, by: plan.narrow.width - cover.bounds.width)
                }
                motion.slide(clip, by: plan.stripOffset)
            }
            if let clip = kept.superlayer {
                motion.slide(clip, by: plan.snapshotOffset)
            }
            let picture = plan.centersChat || (!plan.restoring && plan.snapshotOffset != 0) ? pictures : kept
            motion.fade(picture, delayed: plan.delaysFade)
        }
        // A separate, removable animation owns completion. All visible
        // animations hold their final frames until the cover leaves.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak cover] in
            MainActor.assumeIsolated {
                guard let self, self.cover === cover else { return }
                self.cancel()
            }
        }
        let wait = CABasicAnimation(keyPath: "shadowOpacity")
        wait.fromValue = 0
        wait.toValue = 0
        wait.beginTime = root.convertTime(motion.start, from: nil)
        wait.duration = motion.totalDuration
        root.add(wait, forKey: "lifetime")
        CATransaction.commit()
        CATransaction.commit()
    }
}

/// The window server can show the model layer before it starts the animation.
/// Leave every cover layer at its starting values for that frame.
struct PaneResizeMotion {
    let start = CACurrentMediaTime()
    let duration = SwitchTransitionStyle.duration(SwitchTransitionStyle.taskDuration)
    let crossfade = SwitchTransitionStyle.duration(SwitchTransitionStyle.tabDuration)
    let expansionDelay: CFTimeInterval

    let entryDelay: CFTimeInterval
    var totalDuration: CFTimeInterval { max(duration + expansionDelay, entryDelay + crossfade) }

    init(closing: Bool = false, handoff: Bool = false) {
        entryDelay = handoff ? crossfade : 0
        expansionDelay = handoff ? crossfade : (closing ? duration * 0.4 : 0)
    }

    private let slideCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.3, 1)

    private func add(_ animation: CABasicAnimation, to layer: CALayer, delay: CFTimeInterval = 0) {
        animation.beginTime = layer.convertTime(start + delay, from: nil)
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: animation.keyPath)
    }

    func fade(_ layer: CALayer, delayed: Bool = false) {
        let fadeDuration = delayed ? crossfade : duration
        let fade = SwitchTransitionController.fade(from: 1, to: 0, duration: fadeDuration)
        add(fade, to: layer, delay: expansionDelay + duration - fadeDuration)
    }

    func exit(_ layer: CALayer) {
        let scale = SwitchTransitionStyle.taskScale
        let move = SwitchTransitionController.transform(
            from: CATransform3DIdentity, to: CATransform3DMakeScale(scale, scale, 1), duration: duration, curve: SwitchEasing.exit
        )
        add(move, to: layer)
        add(SwitchTransitionController.fade(from: 1, to: 0, duration: duration), to: layer)
    }

    func handoff(_ plan: PaneResizePlan, in cover: SwitchOverlayView, pictures: CALayer) {
        let images = cover.snapshotLayers
        let background = SwitchTransitionController.backdropColor(for: cover).copy(alpha: 1)
        // Only hide the moving tab's destination. The other pane can
        // crossfade to its replacement while the source is still leaving.
        let shield = CALayer()
        shield.frame = plan.restoring ? plan.otherPane(in: pictures.bounds.size) : pictures.bounds
        shield.backgroundColor = background
        pictures.insertSublayer(shield, at: 0)
        add(SwitchTransitionController.fade(from: 1, to: 0, duration: crossfade), to: shield, delay: entryDelay)
        if plan.reduceMotion {
            exitTab(images[0], by: 0)
            return
        }

        let kept = images[0]
        let source = plan.restoring ? kept : images[1]
        exitTab(source, by: -plan.entryOffset)
        if !plan.restoring {
            exitTab(kept, by: -plan.entryOffset, delay: entryDelay)
        }
        // After the tab leaves, slide the empty pane edge independently of
        // the live destination, which is already measured at its final width.
        let distance = cover.bounds.width - plan.narrow.width
        let direction: CGFloat = plan.pane == 0 ? 1 : -1
        if plan.restoring {
            wipeClip(shield, by: -direction * distance)
        } else if let clip = source.superlayer {
            clip.backgroundColor = background
            wipeClip(clip, by: direction * distance)
        }
        if let strip = images.last { exitTab(strip, by: 0) }
    }

    private func exitTab(_ layer: CALayer, by offset: CGFloat, delay: CFTimeInterval = 0) {
        add(SwitchTransitionController.fade(from: 1, to: 0, duration: crossfade), to: layer, delay: delay)
        guard offset != 0 else { return }
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = layer.position.x
        slide.toValue = layer.position.x + offset
        slide.duration = crossfade
        slide.timingFunction = SwitchEasing.exit.timingFunction
        add(slide, to: layer, delay: delay)
    }

    func focusBar(_ bar: PaneFocusBar, at y: CGFloat, in root: CALayer, tint: Color, restoring: Bool) {
        let line = CALayer()
        line.anchorPoint = CGPoint(x: bar.trailing ? 1 : 0, y: 0)
        line.position = CGPoint(x: bar.trailing ? root.bounds.width : 0, y: y)
        line.bounds.size = CGSize(width: bar.startWidth, height: PaneFocusBar.height)
        line.backgroundColor = NSColor(tint.opacity(PaneFocusBar.opacity)).cgColor
        if !restoring, entryDelay > 0 {
            // The source still owns the captured focus bar during its exit.
            let incoming = CALayer()
            incoming.frame = root.bounds
            root.addSublayer(incoming)
            incoming.addSublayer(line)
            add(SwitchTransitionController.fade(from: 0, to: 1, duration: crossfade), to: incoming, delay: entryDelay)
        } else {
            root.addSublayer(line)
        }
        let width = CABasicAnimation(keyPath: "bounds.size.width")
        width.fromValue = bar.startWidth
        width.toValue = bar.endWidth
        width.duration = duration
        width.timingFunction = slideCurve
        add(width, to: line, delay: expansionDelay)
        let fade = SwitchTransitionController.fade(
            from: restoring ? 0 : 1, to: restoring ? 1 : 0, duration: restoring ? crossfade : duration / 4
        )
        add(fade, to: line, delay: restoring ? entryDelay : expansionDelay + duration - fade.duration)
    }

    func slide(_ layer: CALayer, by offset: CGFloat) {
        guard offset != 0 else { return }
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = layer.position.x
        slide.toValue = layer.position.x + offset
        slide.duration = duration
        // At the midpoint of the crossfade the snapshot has covered 97.5%
        // of its travel, keeping the two copies of the text close together.
        slide.timingFunction = slideCurve
        add(slide, to: layer, delay: expansionDelay)
    }

    func wipe(_ image: CALayer, by offset: CGFloat) {
        guard offset != 0, let clip = image.superlayer else { return }
        wipeClip(clip, by: offset)
    }

    private func wipeClip(_ clip: CALayer, by offset: CGFloat) {
        let mask = CALayer()
        mask.backgroundColor = NSColor.black.cgColor
        mask.frame = clip.bounds
        clip.mask = mask
        slide(mask, by: offset)
    }
}
