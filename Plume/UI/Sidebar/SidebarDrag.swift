import AppKit
import SwiftUI

/// Something Plume lets the user drag: a tab chip, a sidebar task or a group
/// header, carried as a plain-text payload.
nonisolated enum SidebarDragItem: Equatable {
    case tab(UUID)
    case task(UUID)
    case group(UUID)

    private static let prefix = "plume-"

    var payload: String {
        switch self {
        case .tab(let id): "\(Self.prefix)tab:\(id.uuidString)"
        case .task(let id): "\(Self.prefix)task:\(id.uuidString)"
        case .group(let id): "\(Self.prefix)group:\(id.uuidString)"
        }
    }

    init?(payload: String) {
        guard payload.hasPrefix(Self.prefix) else { return nil }
        let parts = payload.dropFirst(Self.prefix.count).split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[1])) else { return nil }
        switch parts[0] {
        case "tab": self = .tab(id)
        case "task": self = .task(id)
        case "group": self = .group(id)
        default: return nil
        }
    }

    /// Starts a drag of this item and records it as the one in flight.
    /// `frame` is the dragged view's, in SwiftUI's global space.
    @MainActor
    func itemProvider(frame: CGRect? = nil) -> NSItemProvider {
        InAppDrag.shared.begin(self, held: frame.map { HeldFrame(frame: $0, grabbedBy: NSApp.currentEvent) })
        return NSItemProvider(object: payload as NSString)
    }
}

/// A dragged item's size, and where its center sits from the pointer.
struct HeldFrame: Equatable {
    let size: CGSize
    let centerOffset: CGSize

    init(size: CGSize, centerOffset: CGSize = .zero) {
        self.size = size
        self.centerOffset = CGSize(
            width: min(max(centerOffset.width, -size.width / 2), size.width / 2),
            height: min(max(centerOffset.height, -size.height / 2), size.height / 2)
        )
    }

    /// `frame` hangs from the top of the window's frame, as SwiftUI's global
    /// space does.
    init(frame: CGRect, grabbedBy event: NSEvent?) {
        guard let event, let window = event.window else {
            self.init(size: frame.size)
            return
        }
        let pointer = CGPoint(x: event.locationInWindow.x, y: window.frame.height - event.locationInWindow.y)
        self.init(
            size: frame.size,
            centerOffset: CGSize(width: frame.midX - pointer.x, height: frame.midY - pointer.y)
        )
    }

    /// Where the drag image's center is with the pointer at `pointer`.
    func center(pointer: CGPoint) -> CGPoint {
        CGPoint(x: pointer.x + centerOffset.width, y: pointer.y + centerOffset.height)
    }
}

/// The in-app drag in flight, and the preview it draws.
///
/// A drop's payload loads only asynchronously, but a destination has to pick
/// its feedback on every pointer move, so it reads the item here. The preview
/// lives only here too: nothing reaches `TaskStore` until the drop.
@MainActor
@Observable
final class InAppDrag {
    static let shared = InAppDrag(watchesMouseButton: true) {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// A dropped item on its way into place, `offset` from it.
    struct Landing: Equatable {
        let item: SidebarDragItem
        var offset: CGSize
    }

    private(set) var item: SidebarDragItem?
    /// Whether the dragged view has given way to its blank space. It turns
    /// true just after the drag begins, once AppKit has taken the drag image
    /// from the view.
    private(set) var isLifted = false
    private(set) var sidebarPlacement: SidebarPlacement?
    /// Closed groups this drag opened by resting on them.
    private(set) var sprungGroups: Set<UUID> = []
    /// The held group, drawn as its header alone until it lands, which is all
    /// its drag image shows.
    private(set) var foldedGroup: UUID?
    private(set) var isRestoringGroups = false
    /// The task whose content area would open the held tab in a new split.
    private(set) var splittingTaskID: UUID?
    private(set) var tabPlacement: TabStripPlacement?
    private(set) var landing: Landing?
    /// An item dropped into a closed group, whose row stays blank while the
    /// list closes over it.
    private(set) var hiding: SidebarDragItem?

    @ObservationIgnored private(set) var held: HeldFrame?
    @ObservationIgnored private let watchesMouseButton: Bool
    /// How long the item outlives the button coming up. The drop arrives
    /// after the release, and a refused drag image takes about this long to
    /// slide back to where it started.
    @ObservationIgnored private let releaseGrace: Duration
    /// Taps the trackpad as the blank space moves to a new place.
    @ObservationIgnored private let tick: () -> Void
    @ObservationIgnored private let tickCooldown: Duration
    @ObservationIgnored private var lastTick: ContinuousClock.Instant?
    /// Outlives the drag leaving and coming back, which is no new place.
    @ObservationIgnored private var lastPlace: Place?
    @ObservationIgnored private let springDelay: Duration
    @ObservationIgnored private(set) var springing: Task<Void, Never>?
    @ObservationIgnored private(set) var isReplayed = false
    @ObservationIgnored private var generation = 0

    private enum Place: Equatable {
        case strip(TabStripPlacement)
        case sidebar(SidebarPlacement)
    }

    /// Whether the held tab would leave its strip for another task or a new
    /// pane, so its strip closes up.
    var isTabLeavingStrip: Bool {
        guard case .tab = item else { return false }
        return sidebarPlacement?.target != nil || splittingTaskID != nil
    }

    /// Whether sidebar rows are giving way to a drag, taking its drop, or
    /// moving as the groups it opened or folded go back.
    var movesSidebarRows: Bool {
        if isRestoringGroups { return true }
        return switch item ?? landing?.item {
        case .task, .group: true
        case .tab, nil: false
        }
    }

    private static let liftDelay: Duration = .milliseconds(50)

    init(
        watchesMouseButton: Bool = false,
        releaseGrace: Duration = .milliseconds(400),
        tickCooldown: Duration = .milliseconds(50),
        springDelay: Duration = .milliseconds(500),
        tick: @escaping () -> Void = {}
    ) {
        self.watchesMouseButton = watchesMouseButton
        self.releaseGrace = releaseGrace
        self.tickCooldown = tickCooldown
        self.springDelay = springDelay
        self.tick = tick
    }

    /// `isReplayed` marks a drag no mouse button holds, which only
    /// `buttonReleased()` or a drop ends.
    func begin(_ item: SidebarDragItem, held: HeldFrame? = nil, isReplayed: Bool = false) {
        generation += 1
        self.item = item
        self.held = held
        self.isReplayed = isReplayed
        lastPlace = nil
        lastTick = nil
        closeSprungGroups()
        foldedGroup = nil
        isRestoringGroups = false
        isLifted = false
        landing = nil
        hiding = nil
        clearFeedback()
        liftSoon(generation)
        if watchesMouseButton, !isReplayed { watchForRelease(generation) }
    }

    /// Ends the drag. A drop calls this first, so a pointer update arriving
    /// after it cannot draw feedback again.
    func end() {
        if item != nil { item = nil }
        held = nil
        isReplayed = false
        if isLifted { isLifted = false }
        clearFeedback()
    }

    /// Ends the drag with `item` going where it has no row.
    func end(hiding item: SidebarDragItem, move: () -> Void) {
        let ended = generation
        hiding = item
        withAnimation(DragMotion.reflow) {
            end()
            move()
        } completion: {
            if self.generation == ended { self.hiding = nil }
        }
    }

    /// Ends the drag after `releaseGrace` unless a drop ended it, or another
    /// drag began, by then.
    @discardableResult
    func buttonReleased() -> Task<Void, Never> {
        let released = generation
        return Task { [releaseGrace] in
            try? await Task.sleep(for: releaseGrace)
            if generation == released, item != nil {
                withAnimation(DragMotion.reflow) { clearFeedback() }
                restoreGroups()
                withAnimation(DragMotion.reveal) { end() }
            }
        }
    }

    /// Draws `item` at `offset` from its place until `settle()`.
    func land(_ item: SidebarDragItem, from offset: CGSize) {
        guard DragMotion.landing != nil else { return }
        landing = Landing(item: item, offset: offset)
    }

    /// Moves the landing item into its place, then puts back the groups the
    /// drag opened or folded.
    func settle() {
        guard let landing, let animation = DragMotion.landing else {
            if item == nil { restoreGroups() }
            return
        }
        withAnimation(animation) {
            self.landing?.offset = .zero
        } completion: {
            guard self.landing?.item == landing.item, self.landing?.offset == .zero else { return }
            self.landing = nil
            self.restoreGroups()
        }
    }

    /// The drag of `item` was refused or cancelled, perhaps by Esc with the
    /// button still down.
    @discardableResult
    func cancelled(_ item: SidebarDragItem) -> Task<Void, Never>? {
        self.item == item ? buttonReleased() : nil
    }

    /// Ignored with no in-app drag in flight, so a foreign drag draws nothing.
    func showSidebarPlacement(_ placement: SidebarPlacement) {
        guard item != nil else { return }
        lift()
        guard sidebarPlacement != placement else { return }
        moved(to: .sidebar(placement))
        withAnimation(DragMotion.reflow) { sidebarPlacement = placement }
        if case .group(let group) = placement.target { springOpenSoon(group) }
    }

    /// The drag left the sidebar, or is over nothing it could drop on there.
    func clearSidebarPlacement() {
        guard sidebarPlacement != nil || !sprungGroups.isEmpty else { return }
        withAnimation(DragMotion.reflow) {
            sidebarPlacement = nil
            closeSprungGroups()
        }
    }

    /// Ignored with no in-app drag in flight, so a foreign drag draws nothing.
    func showTabPlacement(_ placement: TabStripPlacement) {
        guard item != nil else { return }
        lift()
        guard tabPlacement != placement else { return }
        moved(to: .strip(placement))
        withAnimation(DragMotion.reflow) { tabPlacement = placement }
    }

    func clearTabPlacement(in taskID: UUID, pane: Int) {
        guard tabPlacement?.taskID == taskID, tabPlacement?.pane == pane else { return }
        withAnimation(DragMotion.reflow) { tabPlacement = nil }
    }

    /// The held tab is over content that would open it in a new split, or has
    /// left it when nil.
    func showSplit(of taskID: UUID?) {
        guard splittingTaskID != taskID, item != nil || taskID == nil else { return }
        withAnimation(DragMotion.reflow) { splittingTaskID = taskID }
    }

    /// Ticks for a place other than the last one. The first is where the item
    /// already was.
    private func moved(to place: Place) {
        if let lastPlace, lastPlace != place { tickUnlessJustDid() }
        lastPlace = place
    }

    private func springOpenSoon(_ group: UUID) {
        springing?.cancel()
        springing = Task { [weak self, springDelay] in
            try? await Task.sleep(for: springDelay)
            guard !Task.isCancelled, let self, item != nil, sidebarPlacement?.target == .group(group) else { return }
            withAnimation(DragMotion.reflow) { _ = sprungGroups.insert(group) }
            showSidebarPlacement(SidebarPlacement(slot: .task(group: group, index: 0)))
        }
    }

    private func lift() {
        guard !isLifted else { return }
        isLifted = true
        if case .group(let group) = item { withAnimation(DragMotion.reflow) { foldedGroup = group } }
    }

    private func restoreGroups() {
        guard foldedGroup != nil || !sprungGroups.isEmpty else { return }
        let restored = generation
        isRestoringGroups = true
        withAnimation(DragMotion.reflow) {
            foldedGroup = nil
            closeSprungGroups()
        } completion: {
            if self.generation == restored { self.isRestoringGroups = false }
        }
    }

    private func closeSprungGroups() {
        if !sprungGroups.isEmpty { sprungGroups = [] }
    }

    private func tickUnlessJustDid() {
        let now = ContinuousClock.now
        if isReplayed { return }
        if let lastTick, now - lastTick < tickCooldown { return }
        lastTick = now
        tick()
    }

    private func clearFeedback() {
        if sidebarPlacement != nil { sidebarPlacement = nil }
        if splittingTaskID != nil { splittingTaskID = nil }
        if tabPlacement != nil { tabPlacement = nil }
    }

    private func liftSoon(_ lifting: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: Self.liftDelay)
            guard let self, generation == lifting, item != nil else { return }
            lift()
        }
    }

    private func watchForRelease(_ watched: Int) {
        Task { [weak self] in
            while let self, generation == watched, item != nil {
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    buttonReleased()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }
}

/// Where a dragged tab would land: gap `position` of pane `pane`, counted
/// among all of the pane's tabs with the dragged one still in place.
struct TabStripPlacement: Equatable {
    let taskID: UUID
    let pane: Int
    let position: Int
}

/// What a drag over the sidebar shows and would do.
struct SidebarPlacement: Equatable {
    /// Where the held task or group's blank space is.
    var slot: SidebarSlot?
    /// The task or closed group the item would drop into, over `slot`.
    var target: SidebarRowID?
}

extension View {
    /// Starts a drag of `item`. `frame` is this view's, in SwiftUI's global
    /// space.
    func draggableItem(_ item: SidebarDragItem, frame: @escaping () -> CGRect?) -> some View {
        onDrag { item.itemProvider(frame: frame()) }
            .onDragSessionUpdated { session in
                switch session.phase {
                case .ended(.cancel), .ended(.forbidden): InAppDrag.shared.cancelled(item)
                default: break
                }
            }
    }

    /// Outlines this row while a drag would drop into it.
    func sidebarDropOutline(_ row: SidebarRowID) -> some View {
        overlay { SidebarDropOutline(row: row) }
    }
}

private struct SidebarDropOutline: View {
    let row: SidebarRowID

    var body: some View {
        // Always there, because a view being removed fades out where it was
        // while its row slides on.
        RoundedRectangle(cornerRadius: SidebarMetrics.selectionCornerRadius)
            .strokeBorder(.tint, lineWidth: 2)
            .background(.tint.opacity(0.15), in: .rect(cornerRadius: SidebarMetrics.selectionCornerRadius))
            // Scoped to the opacity, so the outline still slides with its row.
            .animation(DragMotion.reveal) {
                $0.opacity(InAppDrag.shared.sidebarPlacement?.target == row ? 1 : 0)
            }
            .allowsHitTesting(false)
    }
}
