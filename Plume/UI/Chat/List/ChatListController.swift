import AppKit
import os
import SwiftUI

/// What the custom chat list is asked to draw, as one value so an update that
/// changes nothing can be told from one that does.
struct ChatListInputs: Equatable {
    var pieces: [ChatPiece] = []
    var tabID: UUID?
    var readinessOwner: UUID?
    /// Room above the first message for whatever floats over the list's top
    /// edge.
    var leadingInset: CGFloat = 0
    /// Room the rows leave beside them at the list's trailing edge, for the
    /// pinned info pane. Rows lay out in what is left.
    var sideReserve: CGFloat = 0
    var animate = true
    /// Insets settle immediately while a pane resize snapshot covers the list.
    var animateInsets = true
    /// The room the floating composer covers, plus the padding below the
    /// last message.
    var trailingInset: CGFloat = 0
    var chatFontSize: CGFloat = AppSettings.defaultChatFontSize
    var workStartedAt: Date?
    /// Resolves relative paths in a clicked link.
    var linkDirectory: URL?
    /// The chat a page over it belongs to, which has no `tabID` of its own.
    var linkTabID: UUID?
    var arrivals: Set<String> = []
    /// Arrivals that wait `ChatListMotion.indicatorHandoffDelay` first.
    var delayedArrivals: Set<String> = []
    /// New piece ids keyed to the optimistic pieces they take over from
    /// (`ChatListMotion.handoffs`), for this update only.
    var handoffs: [String: String] = [:]
}

/// The handle `ChatMessageList` keeps to ask the custom list for a scroll.
///
/// A reference the controller registers itself on, so the SwiftUI side can
/// hold it in `@State` before the view exists.
@MainActor
final class ChatListCommands {
    weak var controller: ChatListController? {
        didSet { controller?.selection.setFindMatches(findHighlights.byPiece, current: findHighlights.current) }
    }

    /// Kept here as well as in the controller's store, so a list mounted
    /// while find is open draws them too.
    private(set) var findHighlights = ChatFindHighlights()

    func setFindHighlights(_ highlights: ChatFindHighlights) {
        findHighlights = highlights
        controller?.selection.setFindMatches(highlights.byPiece, current: highlights.current)
    }

    func setCurrentFindMatch(_ current: ChatFindMatch?) {
        findHighlights.current = current
        controller?.selection.setFindMatches(findHighlights.byPiece, current: current)
    }

    /// Expands a collapsed turn for find without scrolling. Returns whether
    /// it expanded the turn.
    func expandTurnForFind(_ turnKey: String, group: String? = nil) -> Bool {
        expandForFindIfCollapsed(turnKey, group: group)
    }

    /// Scrolls a find match clear of the find bar, expanding the collapsed
    /// turn that hides it first. Returns whether it expanded the turn.
    ///
    /// `reopening` expands a turn find folded whose rebuild may not have
    /// reached the list yet, so its pieces would still read as shown.
    /// `group` is the group hiding the match, which opens too, and alone in
    /// a live turn, which has no row.
    @discardableResult
    func revealMatch(
        _ match: ChatFindMatch,
        turnKey: String?,
        group: String? = nil,
        reopening: Bool = false,
        direction: ChatTextRevealDirection? = nil,
        obstructedTop: CGFloat
    ) -> Bool {
        let expanded = reopening
            ? reopenForFind(turnKey, group: group)
            : expandForFindIfCollapsed(turnKey, group: group)
        if expanded { controller?.jumpIntoNextBuild() }
        controller?.revealText(match.range, in: match.pieceID, obstructedTop: obstructedTop, direction: direction)
        return expanded
    }

    /// Folds the turns find opened back to the overrides they had, holding
    /// `pieceID` where it is on screen through the rebuild. Returns the turns
    /// it folded: a turn the reader has toggled since is theirs, and stays.
    @discardableResult
    func foldFindTurns(_ keys: Set<String>, holding pieceID: String?) -> Set<String> {
        guard !keys.isEmpty, let controller, let tabID = controller.inputs.tabID else { return [] }
        let expansion = ChatTurnExpansion.forTab(tabID)
        let folding = keys.filter(expansion.isOpenedByFind(turn:))
        guard !folding.isEmpty else { return [] }
        if let pieceID { controller.hold(pieceID: pieceID, overridingFollow: true) }
        for key in folding { _ = expansion.foldForFind(turn: key) }
        return folding
    }

    /// Leaves the turns find opened open, as the reader's own.
    func releaseFindTurns(_ keys: Set<String>) {
        guard let tabID = controller?.inputs.tabID else { return }
        let expansion = ChatTurnExpansion.forTab(tabID)
        for key in keys { expansion.releaseFromFind(turn: key) }
    }

    /// The `keys` find still holds open. With no list to ask, all of them.
    func turnsOpenedByFind(among keys: Set<String>) -> Set<String> {
        guard let tabID = controller?.inputs.tabID else { return keys }
        let expansion = ChatTurnExpansion.forTab(tabID)
        return keys.filter(expansion.isOpenedByFind(turn:))
    }

    /// Drops a match reveal still waiting for its piece or its layout.
    func cancelTextReveal() {
        controller?.cancelTextReveal()
    }

    /// The first piece at or below what floats over the list's top edge.
    var topPieceID: String? { controller?.topPieceID }
    var shownPieceIDs: [String] { controller?.inputs.pieces.map(\.id) ?? [] }

    func focusComposer() {
        controller?.focusComposer()
    }

    func jump(to pieceID: String) {
        controller?.scroll(to: .item(pieceID), animated: true)
    }

    func scrollToBottom(animated: Bool) {
        controller?.scroll(to: .bottom, animated: animated)
    }

    /// Pins a just-sent prompt to the top of the viewport. See
    /// `ChatLayoutModel`'s slack.
    func pin(pieceID: String) {
        controller?.pin(pieceID: pieceID)
    }

    func page(up: Bool) {
        controller?.scrollPage(up: up)
    }

    /// Keeps the piece where it is on screen through the next change, if
    /// the reader can see it. See `ChatListController.hold`.
    func hold(pieceID: String, overridingFollow: Bool) {
        controller?.hold(pieceID: pieceID, overridingFollow: overridingFollow)
    }

    /// Keeps a turn's row or group and what it opens, or the row a message
    /// closes above, in view through the next change. See
    /// `ChatListController.toggle`.
    func toggle(rowID: String, turnKey: String?, isExpanding: Bool) {
        controller?.toggle(rowID: rowID, turnKey: turnKey, isExpanding: isExpanding)
    }

    /// Scrolls to a piece that a collapsed turn may be hiding: expands the
    /// turn, then jumps once the piece is in the list. `turnKey` comes from
    /// `ChatTurnCollapse.turnKey(containing:in:)`.
    ///
    /// Only a collapsed turn gets an override: an open turn needs none, and
    /// one on a turn with no row yet would open it once it gains one.
    /// `group`, the group hiding the piece
    /// (`ChatTurnCollapse.groupID(hiding:messageID:in:among:)`), opens too,
    /// and alone in a live turn, which has no row.
    func reveal(pieceID: String, turnKey: String?, group: String? = nil) {
        if expandIfCollapsed(turnKey, group: group) { controller?.jumpIntoNextBuild() }
        controller?.scrollWhenPresent(to: pieceID)
    }

    /// Returns whether it changed an override.
    private func expandIfCollapsed(_ turnKey: String?, group: String?) -> Bool {
        guard let turnKey, let controller, let tabID = controller.inputs.tabID else { return false }
        let expansion = ChatTurnExpansion.forTab(tabID)
        if controller.isCollapsed(turn: turnKey) {
            let openedTurn = expansion.setExpanded(true, turn: turnKey)
            let openedGroup = group.map { expansion.setExpanded(true, group: $0, turn: turnKey) } ?? false
            return openedTurn || openedGroup
        } else if let group, controller.isCollapsed(group: group) {
            return expansion.setExpanded(true, group: group, turn: turnKey)
        }
        return false
    }

    private func expandForFindIfCollapsed(_ turnKey: String?, group: String?) -> Bool {
        guard let turnKey, let controller else { return false }
        if controller.isCollapsed(turn: turnKey) { return reopenForFind(turnKey, group: group) }
        guard let group, controller.isCollapsed(group: group) else { return false }
        return reopenForFind(turnKey, group: group, opensTurn: false)
    }

    private func reopenForFind(_ turnKey: String?, group: String?, opensTurn: Bool = true) -> Bool {
        guard let turnKey, let tabID = controller?.inputs.tabID else { return false }
        let expansion = ChatTurnExpansion.forTab(tabID)
        // A live turn has no row, and an override would outlive it.
        let openedTurn = opensTurn && controller?.hasToggle(turn: turnKey) == true && expansion.expandForFind(turn: turnKey)
        let openedGroup = group.map { expansion.expandForFind(group: $0, turn: turnKey) } ?? false
        return openedTurn || openedGroup
    }
}

/// Owns the custom chat list: the scroll view, the document view, the layout
/// model, the hosts that draw realized items, and the animator.
///
/// Everything that moves the viewport goes through `layoutPass`, which
/// resolves one offset policy per pass — a programmatic scroll in flight,
/// following the bottom, or holding the reader's place — commits the
/// document size, and only then sets the offset. Nothing else writes it.
@MainActor
final class ChatListController: NSObject {
    let scrollView = NSScrollView()
    let documentView = ChatListDocumentView()

    var onToggleAgentMessage: (String) -> Void = { _ in }
    var onToggleUserMessage: (String) -> Void = { _ in }
    var onToggleTurn: (String) -> Void = { _ in }
    /// Nil makes plan rows non-clickable. It sits outside the `inputs` diff,
    /// so a change between nil and non-nil refreshes mounted rows itself.
    var onOpenPlan: (() -> Void)? {
        didSet {
            guard (oldValue == nil) != (onOpenPlan == nil) else { return }
            refreshRoots(Set(hosts.keys))
            documentView.needsLayout = true
        }
    }
    /// Like `onOpenPlan`, a change between nil and non-nil refreshes mounted
    /// rows, which otherwise draw an `Agent` call without its subagent.
    var subagentOpener: ChatSubagentOpener? {
        didSet {
            guard (oldValue == nil) != (subagentOpener == nil) else { return }
            refreshRoots(Set(hosts.keys))
            documentView.needsLayout = true
        }
    }
    var sessionDirectory: ChatSessionDirectory? {
        didSet {
            guard (oldValue == nil) != (sessionDirectory == nil) else { return }
            refreshRoots(Set(hosts.keys))
            documentView.needsLayout = true
        }
    }
    var proposalBoard: ChatProposalBoard? {
        didSet {
            guard oldValue?.tabID != proposalBoard?.tabID else { return }
            refreshRoots(Set(hosts.keys))
            documentView.needsLayout = true
        }
    }
    var repliesSentToParent: Set<String> = [] {
        didSet {
            guard oldValue != repliesSentToParent else { return }
            refreshRoots(Set(hosts.keys))
        }
    }
    var onVisiblePieceIDs: (Set<String>) -> Void = { _ in }
    var onDetachedChange: (Bool) -> Void = { _ in }
    var revealModel: ChatRevealModel?
    var paneFocus: PaneFocusState?
    /// Set on every update. Assigning it restages the rows itself when what
    /// a row draws from it has changed, because a fork marker can appear on a
    /// transcript change that leaves every piece untouched — and an untouched
    /// piece is not otherwise restaged.
    var redoContext: MessageRedoContext? {
        didSet {
            guard redoContext?.renderedState != oldValue?.renderedState else { return }
            refreshRoots(Set(hosts.keys))
        }
    }

    let selection = ChatSelectionStore()
    private var selectionTracker: ChatSelectionTracker?
    private var pointerCursor = ChatPointerCursor()
    /// The last piece the pointer was over, so a move doesn't reparse its
    /// markdown to look for a link.
    private var pointerText: (id: String, text: ChatSelectableText)?

    private(set) var inputs = ChatListInputs()
    private var model = ChatLayoutModel()
    private var items: [String: Item] = [:]
    private var hosts: [String: Host] = [:]
    private var pool: [NSHostingView<AnyView>] = []
    private var pendingMeasurements: [Measurement] = []
    private lazy var animator = ChatListAnimator(view: documentView)

    /// Whether the viewport tracks the bottom as content grows. Only a
    /// scroll the reader made can turn it off; a scroll the list made never
    /// counts.
    private var isFollowing = true
    /// How far above the bottom the reader settled while still counting as
    /// following, so growth keeps that gap rather than snapping it shut.
    private var followDistance: CGFloat = 0
    private var wheelMonitor: Any?
    /// Which way the trackpad gesture in flight is going, decided once as it
    /// begins so a diagonal drift cannot hand it back and forth mid-gesture.
    private var wheelGestureIsVertical: Bool?
    private var isDetached = false
    /// The item under the viewport's top edge and how far into it the reader
    /// is, captured whenever the reader scrolls, so heights changing above
    /// them move nothing they can see.
    private var readerAnchor: (id: String, distance: CGFloat)?
    /// A toggle waiting for the rebuild that opens or closes its row.
    private var pendingToggle: PendingToggle?
    /// What the last toggle opened, kept in view until its rows measure.
    private var toggledItem: (rowID: String, endID: String)?
    /// A row the reader closed, still closing up under a held anchor
    /// (`followOnceClosed`).
    private var closingRow: ClosingRow?
    /// The `followDistance` of a reader who was following the bottom until
    /// something they opened held the list still. Closing any row follows
    /// again from it. Only reaching the bottom, their own scroll or a jump
    /// clears it.
    private var interruptedFollow: CGFloat?
    private var easedOffset: CGFloat?
    private var isOwnScroll = false
    private var isLayingOut = false
    /// AppKit throws once a window needs more constraint passes in one display
    /// cycle than it has views. A pass that re-dirties the list — a realized
    /// range measurements keep moving — would spin until it does, so passes
    /// past this budget wait for the next run-loop turn instead.
    static let passBudgetPerTurn = 64
    private(set) var passesThisTurn = 0
    private(set) var passesRun = 0
    private var followUpPassScheduled = false
    /// The offset the policy last asked for. A pass writes the offset only
    /// when its policy asks for a different one, so a reader mid-gesture —
    /// rubber-banding past the end included — is left where they are.
    private var lastResolvedOffset: CGFloat?
    /// Where the last layout pass left the viewport. A bounds change that
    /// leaves the offset here moved nothing, whatever posted it.
    private var lastPlacedOffset: CGFloat?
    var readingPositions = ChatReadingPositions.shared
    /// The position this tab was left at, held until its pieces arrive.
    private var pendingRestore: ChatReadingPosition?
    private var consumedArrivals: Set<String> = []
    private var arriving: Set<String> = []
    /// Rows arriving in, or leaving, a bubble whose other rows stay. Only
    /// their content fades, so the bubble's fill stays solid around them.
    private var fadesInsideBubble: Set<String> = []
    /// Pieces that fade and collapse in place of vanishing — a working
    /// indicator, or the rows a collapsing agent message hides — each keyed
    /// to the nearest piece above it that stays.
    private var departing: [String: Departure] = [:]
    /// The runs folding or opening now, keyed by the ease that times each.
    private var folds: [String: ChatFoldRun] = [:]
    private var foldOfRow: [String: String] = [:]
    private var foldCount = 0
    /// When the animator last drew, which every run's `elapsed` counts to.
    private var lastFrame: TimeInterval?
    /// Stands in for Settings ▸ Debug in a test.
    var foldSpeedOverride: Double?
    private var foldSpeed: Double { foldSpeedOverride ?? ChatFoldRun.speed }
    /// Stands in for the system's Reduce Motion setting in a test.
    var reducesMotionOverride: Bool?
    private var reducesMotion: Bool {
        reducesMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
    /// What each turn's row taking over from a group in this rebuild should
    /// wipe from.
    private var handedOverCaptions: [String: String] = [:]
    private var publishedVisibleIDs: Set<String> = []
    private var pendingPin: String?
    /// A piece to jump to once a rebuild brings it, from `scrollWhenPresent`.
    private var pendingJump: String?
    /// A find match to scroll to once a rebuild brings its piece, or once
    /// a scroll to the piece realizes it and its text lays out.
    private var pendingText: TextTarget?
    /// A jump or find that expanded a turn or group, which the next build
    /// of the pieces opens. Its target may already be in the list, so
    /// nothing else is pending.
    private var jumpsIntoNextBuild = false

    private struct TextTarget: Equatable {
        let pieceID: String
        let range: Range<Int>
        let obstructedTop: CGFloat
        var direction: ChatTextRevealDirection?
        /// Whether the scroll already went to the piece's top for want of
        /// the match's line, and now waits for that line to lay out.
        var isRefining = false
        /// When the scroll to the piece's top landed. A layout reported
        /// mid-scroll would place the line against a moving viewport.
        var landedAt: CFTimeInterval?
    }

    private static let leadingInsetID = "plume.leading.inset"
    private static let dockID = "plume.trailing.dock"
    private static let insetEaseKey = "plume.trailingInset"
    private static let columnSlidePrefix = "plume.columnSlide."
    /// Prefixes a row's id to key the ease of the gap above it.
    private static let gapEasePrefix = "plume.gap/"
    private static func gapEaseID(_ key: String) -> String? {
        key.hasPrefix(gapEasePrefix) ? String(key.dropFirst(gapEasePrefix.count)) : nil
    }
    /// Prefixes the ease that times a `ChatFoldRun`.
    private static let foldPrefix = "plume.fold/"
    private static let poolLimit = 40

    /// About a line or two of body text left showing above a freshly pinned
    /// prompt. Scaled to the chat's own font size rather than a fixed point,
    /// so it still reads as "a line or two" at a size other than the default.
    private var pinTopInset: CGFloat { inputs.chatFontSize * 2.5 }

    private enum Item {
        case leadingInset
        case piece(ChatPiece)
        case dock
    }

    private struct Host {
        let view: NSHostingView<AnyView>
        let state: ChatListItemState
        let generation: Int
        /// The row width its content was laid out and measured at.
        var width: CGFloat
    }

    private struct PendingToggle {
        var rowID: String
        var turnKey: String?
        var isExpanding: Bool
        var previousIDs: Set<String>
    }

    private struct ClosingRow {
        /// The rows the close leaves, so content arriving with it or later
        /// doesn't count toward where it ends.
        let remaining: Set<String>
        /// The faded piece a closing message leaves above its toggle row, and
        /// the reader's distance from it before the rows below it closed.
        var foldedTail: (id: String, distance: CGFloat)?
        /// How far the faded piece started above the viewport's top as the
        /// reader closed the message, before any height left.
        var initialTailDistance: CGFloat = 0
        var hasMeasuredTail = false
    }

    private struct Departure {
        let piece: ChatPiece
        var after: String?
        /// Its place in the pieces it left, so several departing after the
        /// same piece keep their order.
        let order: Int
        /// Part of a fold rather than an indicator leaving, so it closes up
        /// on the fold's curve.
        let isFold: Bool
        /// An indicator leaving as a fold starts: it drops out of sight at
        /// once, so it never reads beside the turn's row taking over.
        var hidesAtOnce = false
        /// How much of the row sat above the viewport as it left.
        var hiddenSpan: CGFloat = 0
        /// The row's full gap and height, and how it was drawn as it left.
        var gap: CGFloat = 0
        var height: CGFloat = 0
        var drawn = ChatFoldRun.Frame(height: 0, contentTop: 0, opacity: 1)
        var isCollapsing = false
        /// What it left after before each row it was moved below, oldest
        /// first, for when such a row leaves the list without departing.
        var leftAfter: [String?] = []
    }

    private struct Measurement {
        let id: String
        let height: CGFloat
        let width: CGFloat
        let generation: Int
    }

    override init() {
        super.init()
        documentView.controller = self
        documentView.wantsLayer = true
        scrollView.documentView = documentView
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.drawsBackground = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.horizontalScrollElasticity = .none
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipBoundsChanged), name: NSView.boundsDidChangeNotification, object: clip
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipFrameChanged), name: NSView.frameDidChangeNotification, object: clip
        )
        animator.onTick = { [weak self] now in self?.tick(at: now) }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.routeWheel(event) ?? event
        }
        selectionTracker = ChatSelectionTracker(controller: self)
        selection.layouts.didRecordLayout = { [weak self] pieceID in self?.textDidLayOut(in: pieceID) }
    }

    /// Breaks the display link's hold on the animator; nothing else keeps
    /// the controller alive once its view is gone.
    func tearDown() {
        if let tabID = inputs.tabID { readingPositions[tabID] = readingPosition }
        animator.invalidate()
        NotificationCenter.default.removeObserver(self)
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        wheelMonitor = nil
        selectionTracker?.tearDown()
        selectionTracker = nil
    }

    // MARK: - Nested scroll views

    /// A row's own scroll view takes every wheel event over it, including a
    /// vertical one it has no use for: a code block scrolls sideways only,
    /// and AppKit still lets it swallow the scroll that should move the
    /// list. A vertical gesture over a row scroller with no vertical room
    /// goes to the list instead. One that can scroll vertically, a disclosed
    /// tool result, keeps what it is given.
    private func routeWheel(_ event: NSEvent) -> NSEvent? {
        guard let window = scrollView.window, event.window === window,
              let hit = window.contentView?.hitTest(event.locationInWindow),
              hit.isDescendant(of: documentView),
              let inner = nearestScrollView(above: hit)
        else { return event }
        let room = (inner.documentView?.frame.height ?? 0) - inner.contentView.bounds.height
        guard room <= 0.5 else { return event }
        if event.phase == .began || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            wheelGestureIsVertical = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
        }
        defer {
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                wheelGestureIsVertical = nil
            }
        }
        guard wheelGestureIsVertical == true else { return event }
        scrollView.scrollWheel(with: event)
        return nil
    }

    /// The closest scroll view between a hit view and the list's own, or nil
    /// when the hit lands straight on the list.
    private func nearestScrollView(above view: NSView) -> NSScrollView? {
        var current: NSView? = view
        while let view = current, view !== scrollView {
            if let scroll = view as? NSScrollView { return scroll }
            current = view.superview
        }
        return nil
    }

    // MARK: - Inputs

    func update(_ new: ChatListInputs) {
        #if DEBUG
        SwitchLatencyProbe.time("listUpdate") { updateNow(new) }
        #else
        updateNow(new)
        #endif
    }

    private func updateNow(_ new: ChatListInputs) {
        let old = inputs
        if new.tabID != old.tabID {
            if let tabID = old.tabID { readingPositions[tabID] = readingPosition }
            pendingRestore = new.tabID.flatMap { readingPositions[$0] } ?? .bottom
        }
        inputs = new
        var stale: Set<String> = []

        if new.pieces != old.pieces || new.tabID != old.tabID {
            pointerText = nil
            selection.update(pieces: new.pieces, previousIDs: new.tabID == old.tabID ? old.pieces.map(\.id) : [])
            if selection.selection == nil {
                // Out of SwiftUI's update pass before moving first responder.
                DispatchQueue.main.async { [weak self] in self?.returnFocusToComposer() }
            }
        }
        if new.pieces != old.pieces || new.tabID != old.tabID
            || (new.leadingInset == 0) != (old.leadingInset == 0) {
            stale.formUnion(rebuildItems(previous: old.pieces, allowsDepartures: new.tabID == old.tabID))
            jumpsIntoNextBuild = false
            if let id = pendingJump, items[id] != nil {
                pendingJump = nil
                scroll(to: .item(id), animated: true)
            }
            if let target = pendingText, !target.isRefining, items[target.pieceID] != nil {
                pendingText = nil
                revealText(target.range, in: target.pieceID, obstructedTop: target.obstructedTop, direction: target.direction)
            }
        }
        restorePendingPosition()
        let stopsInsetMotion = old.animateInsets && !new.animateInsets
        if stopsInsetMotion, let layer = documentView.layer {
            for key in layer.animationKeys() ?? [] where key.hasPrefix(Self.columnSlidePrefix) {
                layer.removeAnimation(forKey: key)
            }
        }
        if new.trailingInset != old.trailingInset || stopsInsetMotion {
            if new.animate, new.animateInsets, model.viewportHeight > 0, documentView.window != nil {
                animator.ease(Self.insetEaseKey, from: model.trailingInset, to: new.trailingInset, duration: 0.2)
            } else {
                animator.cancelEase(Self.insetEaseKey)
                model.trailingInset = new.trailingInset
            }
        }
        if new.sideReserve != old.sideReserve, new.animate, new.animateInsets, !reducesMotion, documentView.window != nil {
            slideFromPreviousColumn(by: (new.sideReserve - old.sideReserve) / 2)
        }
        if new.animate != old.animate {
            if !new.animate {
                let leaving = !departing.isEmpty
                for key in Array(folds.keys) { finishFold(key, at: .infinity) }
                for key in animator.eases.keys { animator.cancelEase(key) }
                if leaving {
                    departing.removeAll()
                    _ = rebuildItems(previous: new.pieces)
                }
                model.snapDisplayHeights()
                model.trailingInset = new.trailingInset
                for host in hosts.values {
                    host.state.containerHeight = nil
                    resetOpacity(of: host)
                }
                fadesInsideBubble.removeAll()
                arriving.removeAll()
            } else {
                for (id, host) in hosts { host.state.containerHeight = model.displayHeight(of: id) }
            }
        }
        if new.chatFontSize != old.chatFontSize || new.workStartedAt != old.workStartedAt
            || new.linkDirectory != old.linkDirectory || new.linkTabID != old.linkTabID {
            stale.formUnion(hosts.keys)
        }
        if new.leadingInset != old.leadingInset {
            stale.insert(Self.leadingInsetID)
        }
        refreshRoots(stale)
        documentView.needsLayout = true
    }

    /// Returns the ids of realized pieces whose content changed.
    private func rebuildItems(previous: [ChatPiece], allowsDepartures: Bool = false) -> Set<String> {
        var next: [String: Item] = [:]
        var layoutItems: [ChatLayoutItem] = []
        layoutItems.reserveCapacity(inputs.pieces.count + 3)
        let width = max(1, model.measurementWidth)
        if inputs.leadingInset > 0 {
            next[Self.leadingInsetID] = .leadingInset
            layoutItems.append(ChatLayoutItem(id: Self.leadingInsetID, estimatedHeight: inputs.leadingInset))
        }
        for piece in inputs.pieces {
            next[piece.id] = .piece(piece)
        }
        if allowsDepartures { startDepartures(from: previous, staying: next) }
        let toggledRow = pendingToggle.flatMap { $0.isExpanding ? $0.rowID : nil }
        settleToggle()
        var (returned, returnedFolds) = endFoldsIntoOpenedRows(
            next, inMotion: allowsDepartures && foldsMove, toggled: isJumping ? nil : toggledRow
        )
        keepOrderPastReturningRows(next)
        for (id, departure) in departing where next[id] != nil {
            if departure.isFold, foldsMove, let host = hosts[id] {
                returnedFolds[id] = .init(
                    height: model.displayHeight(of: id), contentTop: host.state.foldContentTop ?? 0,
                    opacity: shownOpacity(of: host)
                )
            } else {
                model.setGapOffset(0, for: id)
            }
            departing[id] = nil
            animator.cancelEase(id)
            fadesInsideBubble.remove(id)
            hosts[id].map(resetOpacity)
            returned.insert(id)
        }
        let (openings, openers) = allowsDepartures && foldsMove
            ? openingPieces(previous: previous, returned: Set(returnedFolds.keys), toggled: toggledRow) : ([], [:])
        returnedFolds.merge(openers) { returned, _ in returned }
        var departuresAfter: [String?: [Departure]] = [:]
        // One leaving after a piece that leaves too goes right after it.
        let successors = handoffSuccessors(among: next)
        for (id, departure) in departing {
            var place: String?
            for after in [departure.after] + departure.leftAfter.reversed() {
                guard let after else { break }
                if next[after] != nil || departing[after] != nil {
                    place = after
                    break
                }
                if let successor = successors[after] {
                    departing[id]?.leftAfter.append(departure.after)
                    departing[id]?.after = successor
                    place = successor
                    break
                }
            }
            departuresAfter[place, default: []].append(departing[id] ?? departure)
        }
        func appendDepartures(after id: String?) {
            for piece in (departuresAfter[id] ?? []).sorted(by: { $0.order < $1.order }).map(\.piece) {
                next[piece.id] = .piece(piece)
                // Its inset is folded into the collapsing height, so the
                // content below closes up continuously.
                layoutItems.append(ChatLayoutItem(id: piece.id, estimatedHeight: 0))
                appendDepartures(after: piece.id)
            }
        }
        handedOverCaptions = [:]
        for piece in inputs.pieces {
            let predecessor = inputs.handoffs[piece.id].flatMap { items[$0] == nil ? nil : $0 }
            if let predecessor, case .piece(let old) = items[predecessor], case .turnGroup(let group) = old.content {
                handedOverCaptions[piece.id] = ChatTurnRow.caption(of: group)
            }
            layoutItems.append(ChatLayoutItem(
                id: piece.id,
                topInset: piece.paysInsetOutside ? piece.topInset : 0,
                bottomInset: piece.bottomInset,
                estimatedHeight: predecessor.map { model.targetHeight(of: $0) }
                    ?? ChatPieceEstimate.height(of: piece, width: width)
            ))
            appendDepartures(after: piece.id)
        }
        appendDepartures(after: nil)
        if inputs.tabID != nil {
            next[Self.dockID] = .dock
            layoutItems.append(ChatLayoutItem(id: Self.dockID, estimatedHeight: 0))
        }
        handAnchorsOver(among: next)
        items = next
        keepReaderAnchor(among: next)
        // A turn whose only work was its last group closes nothing, but its
        // row takes over from that group and widens the gaps all the same.
        let widensGaps = foldsMove
            && (!handedOverCaptions.isEmpty || !openings.isEmpty
                || departing.values.contains { $0.isFold && !$0.isCollapsing })
        // Gaps still easing when their rows change ends, and those of rows
        // coming back from a fold, carry on from what is drawn too.
        let carriesGaps = widensGaps || model.hasGapOffsets || !returned.isEmpty
        let previousGaps = carriesGaps ? shownGaps(of: layoutItems) : [:]
        let scrolledRow = scrolledRow(staying: next)
        let anchorGap = readerAnchor.map { model.displayTopInset(of: handedOver($0.id)) }
        model.setItems(layoutItems)
        for key in animator.eases.keys {
            if let id = Self.gapEaseID(key), next[id] == nil { animator.cancelEase(key) }
        }
        pruneFolds()
        let openingIDs = Set(openings.joined().map(\.id))
        for id in returned where !openingIDs.contains(id) {
            animateHeight(of: id, from: model.displayHeight(of: id), to: model.targetHeight(of: id))
            if foldOfRow[id] == nil { hosts[id]?.state.foldContentTop = nil }
            if let host = hosts[id], let item = next[id] { applyClipping(for: item, view: host.view, state: host.state) }
        }
        let starting = departing.filter { !$0.value.isCollapsing }
        let closing = closingRuns(of: starting, gaps: previousGaps)
        let opening = openingRuns(of: openings, drawn: returnedFolds, openers: Set(openers.keys))
        let runs = closing + opening
        if carriesGaps {
            // The gaps move with the space, after the rows fade. A run
            // already folding into a row shares out that row's gap itself.
            let timing = closing.first ?? opening.first
            let summaries = Set(folds.values.compactMap(\.summary?.id))
            easeGaps(
                of: layoutItems.filter {
                    foldOfRow[$0.id] == nil && !openingIDs.contains($0.id) && !summaries.contains($0.id)
                }, from: previousGaps,
                duration: widensGaps ? (timing?.spaceDuration ?? HomeSectionReveal.collapseDuration(count: 0)) / foldSpeed : 0.2,
                delay: (timing?.fadeDuration ?? 0) / foldSpeed,
                curve: widensGaps ? .spring : .easeOut
            )
        }
        // An opening row's height takes over the space it drew, gap and all.
        if let anchorGap, let anchor = readerAnchor, !openingIDs.contains(anchor.id) { keepReader(pastGap: anchorGap) }
        for (id, departure) in starting where !departure.isFold {
            if runs.contains(where: { !$0.isOpening }) { departing[id]?.hidesAtOnce = true }
            fadeOut(id)
        }
        for run in runs { begin(run) }
        for key in folds.keys { applyFold(key, at: lastFrame ?? CACurrentMediaTime()) }
        if let scrolledRow { keepScroll(on: scrolledRow) }
        for id in Array(hosts.keys) where next[id] == nil { free(id, force: true) }
        consumedArrivals = consumedArrivals.intersection(next.keys)

        var before: [String: ChatPiece] = [:]
        for piece in previous { before[piece.id] = piece }
        return Set(inputs.pieces.filter { self.hosts[$0.id] != nil && before[$0.id] != $0 }.map(\.id))
    }

    private func handoffSuccessors(among next: [String: Item]) -> [String: String] {
        guard !inputs.handoffs.isEmpty else { return [:] }
        var successors: [String: String] = [:]
        for piece in inputs.pieces {
            guard let old = inputs.handoffs[piece.id], next[old] == nil, successors[old] == nil else { continue }
            successors[old] = piece.id
        }
        return successors
    }

    /// Moves the pin, a pending jump and the reader's anchor from an
    /// optimistic piece onto the transcript's piece that replaces it, so the
    /// swap moves nothing.
    private func handAnchorsOver(among next: [String: Item]) {
        guard !inputs.handoffs.isEmpty else { return }
        let successors = handoffSuccessors(among: next)
        if let pin = model.anchorID, let successor = successors[pin] { model.moveAnchor(to: successor) }
        if let pin = pendingPin, let successor = successors[pin] { pendingPin = successor }
        if let jump = pendingJump, let successor = successors[jump] { pendingJump = successor }
        if let anchor = readerAnchor, let successor = successors[anchor.id] {
            readerAnchor = (id: successor, distance: anchor.distance)
        }
    }

    /// Moves the reader's anchor off a piece that is leaving, onto the
    /// nearest one above it that stays, at the same place on screen.
    /// Otherwise the anchor would resolve against an id the model no longer
    /// has, and the list would jump to the top.
    private func keepReaderAnchor(among next: [String: Item]) {
        guard let anchor = readerAnchor, next[anchor.id] == nil, var index = model.index(of: anchor.id) else { return }
        let offset = model.slotTop(of: anchor.id) + anchor.distance
        while index > 0 {
            index -= 1
            let id = model.id(at: index)
            guard next[id] != nil else { continue }
            readerAnchor = (id: id, distance: offset - model.slotTop(of: id))
            return
        }
        readerAnchor = nil
    }

    /// Rebuilds the named roots from the current inputs. A host keeps its
    /// generation, so the measurement its new content reports still applies.
    private func refreshRoots(_ ids: Set<String>) {
        for id in ids {
            guard let host = hosts[id], let item = items[id] else { continue }
            if host.width != model.measurementWidth, departing[id] == nil {
                remeasure(id: id, item: item, host: host)
                continue
            }
            host.view.rootView = makeRoot(for: item, id: id, state: host.state, generation: host.generation)
            applyClipping(for: item, view: host.view, state: host.state)
        }
    }

    /// Estimates depend on the width, which the first layout pass is the
    /// first to know.
    private func reestimateUnmeasured() {
        let width = max(1, model.measurementWidth)
        var estimates: [String: CGFloat] = [:]
        for piece in inputs.pieces where !model.hasMeasurement(piece.id) {
            estimates[piece.id] = ChatPieceEstimate.height(of: piece, width: width)
        }
        model.updateEstimates(estimates)
    }

    // MARK: - Reading position

    /// Where the reader is, or is headed if a scroll is in flight.
    var readingPosition: ChatReadingPosition {
        if let target = animator.scroll?.target {
            switch target {
            case .bottom: return .bottom
            case let .item(id): return .anchor(id: id, distance: -inputs.leadingInset)
            case let .itemOffset(id, distance): return .anchor(id: id, distance: distance)
            case .offset:
                let destination = resolve(target)
                guard destination < model.maxOffset, let anchor = model.readerAnchor(offset: destination) else { return .bottom }
                return .anchor(id: anchor.id, distance: anchor.distance)
            }
        }
        if let pendingRestore { return pendingRestore }
        if isFollowing || isReturningToBottom { return .bottom }
        let anchor = readerAnchor ?? model.readerAnchor(offset: scrollView.contentView.bounds.origin.y)
        return anchor.map { .anchor(id: $0.id, distance: $0.distance) } ?? .bottom
    }

    /// Waits for the pieces, since a remounted chat builds them after its
    /// list exists. An anchor on a piece that has since gone falls back to
    /// the bottom.
    private func restorePendingPosition() {
        guard let position = pendingRestore, !inputs.pieces.isEmpty else { return }
        pendingRestore = nil
        animator.cancelScroll()
        easedOffset = nil
        followDistance = 0
        lastResolvedOffset = nil
        closingRow = nil
        interruptedFollow = nil
        if case let .anchor(id, distance) = position, items[id] != nil {
            isFollowing = false
            readerAnchor = (id: id, distance: distance)
        } else if position == .top, let first = inputs.pieces.first {
            isFollowing = false
            readerAnchor = (id: first.id, distance: -inputs.leadingInset)
        } else {
            isFollowing = true
            readerAnchor = nil
        }
    }

    /// Where a list with no tab opens. A tab's list opens where the reader
    /// left it instead.
    func open(at position: ChatReadingPosition) {
        guard inputs.tabID == nil, inputs.pieces.isEmpty else { return }
        pendingRestore = position
    }

    // MARK: - Commands

    func scroll(to target: ChatListScrollTarget, animated: Bool, duration: TimeInterval = 0.3) {
        pendingRestore = nil
        pendingJump = nil
        interruptedFollow = nil
        if case .itemOffset = target {} else { pendingText = nil }
        animator.cancelScroll()
        easedOffset = nil
        let clip = scrollView.contentView
        let canAnimate = animated && inputs.animate && model.viewportHeight > 0 && documentView.window != nil
        if canAnimate {
            animator.beginScroll(from: clip.bounds.origin.y, to: target, duration: duration)
            easedOffset = clip.bounds.origin.y
        } else {
            land(target)
        }
        documentView.needsLayout = true
    }

    /// Scrolls by the visible height less the floating insets and a line of
    /// overlap. Aimed from where an in-flight scroll is headed, so a held key
    /// keeps paging.
    func scrollPage(up: Bool) {
        let visible = model.viewportHeight - inputs.leadingInset - inputs.trailingInset
        let page = max(visible - Self.pageOverlap, Self.pageOverlap)
        let origin = animator.scroll.map { resolve($0.target) } ?? scrollView.contentView.bounds.origin.y
        scroll(to: .offset(origin + (up ? -page : page)), animated: true)
    }

    private static let pageOverlap: CGFloat = 20

    /// Marks the next build as part of a jump or find that expanded what it
    /// reaches into. A toggle or a scroll by the reader drops the mark.
    func jumpIntoNextBuild() {
        jumpsIntoNextBuild = true
    }

    /// Jumps to the piece now if the list holds it, or after the rebuild
    /// that brings it. A scroll by the reader drops the wait.
    func scrollWhenPresent(to pieceID: String) {
        if items[pieceID] != nil {
            pendingJump = nil
            scroll(to: .item(pieceID), animated: true)
        } else {
            pendingJump = pieceID
        }
    }

    /// Scrolls the line holding `range` into the middle third of the band
    /// between `obstructedTop` and the floating composer, by the shortest
    /// way (`ChatTextRevealPlacement`). A piece not realized yet goes to the
    /// band's top first, and its line is placed once it lays out, by
    /// `direction` when one is given.
    func revealText(
        _ range: Range<Int>, in pieceID: String, obstructedTop: CGFloat, direction: ChatTextRevealDirection? = nil
    ) {
        guard items[pieceID] != nil else {
            pendingText = TextTarget(pieceID: pieceID, range: range, obstructedTop: obstructedTop, direction: direction)
            return
        }
        let top = max(inputs.leadingInset, obstructedTop)
        let refining = pendingText.flatMap { $0.pieceID == pieceID && $0.isRefining ? $0 : nil }
        pendingText = nil
        guard let line = lineRect(of: range, in: pieceID) else {
            if let refining {
                // Keep waiting for the line's `Text` to report a layout,
                // until `textRefineWindow` runs out. A piece can hold any
                // number of `Text`s, each reporting its own layout first.
                pendingText = refining
                return
            }
            // Set first: an unanimated scroll lands, and schedules the retry,
            // before `scroll(to:)` returns.
            pendingText = TextTarget(
                pieceID: pieceID, range: range, obstructedTop: obstructedTop, direction: direction, isRefining: true
            )
            scroll(to: .itemOffset(pieceID, distance: -top), animated: true)
            return
        }
        let offset = animator.scroll.map { resolve($0.target) } ?? scrollView.contentView.bounds.origin.y
        let placement = ChatTextRevealPlacement(viewportHeight: model.viewportHeight, top: top, bottom: model.trailingInset)
        // Refining, the viewport sits where the scroll to the piece put it,
        // which says nothing about where the line came from.
        let destination: CGFloat? = if refining != nil, let direction {
            placement.offset(placing: line.minY, line.maxY, stepping: direction)
        } else {
            placement.offset(placing: line.minY, line.maxY, from: offset)
        }
        // A scroll in flight is retargeted at the piece even when it already
        // ends well placed, so it lands anchored there.
        guard let destination = destination ?? (animator.scroll == nil ? nil : offset) else { return }
        scroll(to: .itemOffset(pieceID, distance: destination - model.slotTop(of: pieceID)), animated: true)
    }

    /// A layout reported later than this is the text changing, not the row
    /// arriving, and must not move a reader who has settled.
    private static let textRefineWindow: CFTimeInterval = 1

    func cancelTextReveal() {
        pendingText = nil
    }

    /// Places a landed reveal's line once its `Text` has laid out, out of
    /// the SwiftUI update that reported it.
    private func textDidLayOut(in pieceID: String) {
        guard let target = pendingText, target.pieceID == pieceID, let landedAt = target.landedAt else { return }
        guard CACurrentMediaTime() - landedAt < Self.textRefineWindow else {
            pendingText = nil
            return
        }
        DispatchQueue.main.async { [weak self] in self?.refineTextReveal(target) }
    }

    /// Only for the reveal that scheduled it: a reader's scroll or a newer
    /// reveal has replaced or dropped it otherwise.
    private func refineTextReveal(_ target: TextTarget) {
        guard pendingText == target else { return }
        revealText(target.range, in: target.pieceID, obstructedTop: target.obstructedTop, direction: target.direction)
    }

    /// The first line `range` reaches, in document coordinates. Nil until
    /// the piece is realized and the `Text` holding `range` has laid out.
    private func lineRect(of range: Range<Int>, in pieceID: String) -> CGRect? {
        guard let host = hosts[pieceID] else { return nil }
        let entry = selection.layouts.sortedEntries(of: pieceID).last {
            $0.offset <= range.lowerBound && $0.layout != nil && !$0.frame.isEmpty
        }
        guard let entry, let layout = entry.layout, let origin = ChatTextGeometry.origin(of: layout),
              range.lowerBound < entry.offset + max(entry.text.utf16.count, 1) else { return nil }
        let local = range.lowerBound - entry.offset
        let lineStarts = WordReveal.lineStarts(
            of: layout, from: origin, paragraphStarts: WordReveal.paragraphStarts(in: entry.text)
        )
        for (textLine, lineStart) in zip(layout, lineStarts) {
            let reaches = textLine.contains { run in
                run.contains { slice in
                    guard let index = slice.characterIndices.first else { return false }
                    return lineStart + origin.distance(to: index) >= local
                }
            }
            guard reaches else { continue }
            let rect = textLine.typographicBounds.rect.offsetBy(dx: entry.frame.minX, dy: entry.frame.minY)
            return host.view.convert(rect, to: documentView)
        }
        return nil
    }

    /// The first piece whose slot reaches below the list's leading inset.
    var topPieceID: String? {
        let offset = scrollView.contentView.bounds.origin.y + inputs.leadingInset
        guard let anchor = model.readerAnchor(offset: offset) else { return nil }
        if case .piece? = items[anchor.id] { return anchor.id }
        let anchorTop = model.slotTop(of: anchor.id)
        return inputs.pieces.first { model.slotTop(of: $0.id) >= anchorTop }?.id
    }

    func isCollapsed(turn key: String) -> Bool {
        let id = ChatTurnCollapse.toggleID(key)
        return inputs.pieces.contains { piece in
            guard piece.id == id, case .turnToggle(let toggle) = piece.content else { return false }
            return !toggle.isExpanded
        }
    }

    func hasToggle(turn key: String) -> Bool {
        let id = ChatTurnCollapse.toggleID(key)
        return inputs.pieces.contains { $0.id == id }
    }

    func isCollapsed(group id: String) -> Bool {
        inputs.pieces.contains { piece in
            guard piece.id == id, case .turnGroup(let group) = piece.content else { return false }
            return !group.isExpanded
        }
    }

    func pin(pieceID: String) {
        pendingPin = pieceID
        model.setAnchor(pieceID, inset: pinTopInset)
        scroll(to: .bottom, animated: true)
    }

    /// Anchors the reader on the piece, so a change around it — a message
    /// collapsing above the row that collapsed it — leaves it where it is
    /// on screen. Only for a piece the reader can see, and never mid-scroll.
    ///
    /// Following the bottom wins unless `overridingFollow`: rows opening
    /// below a reader at the bottom would otherwise push up the very text
    /// they asked to read.
    func hold(pieceID: String, overridingFollow: Bool) {
        guard easedOffset == nil, overridingFollow || !(isFollowing || isReturningToBottom), isInViewport(pieceID) else { return }
        closingRow = nil
        if isFollowing { interruptedFollow = followDistance }
        isFollowing = false
        followDistance = 0
        holdReader(on: pieceID)
    }

    private func holdReader(on pieceID: String) {
        readerAnchor = (id: pieceID, distance: scrollView.contentView.bounds.origin.y - model.slotTop(of: pieceID))
    }

    /// Counts the blank space above the composer, where `visibleIDs` stops
    /// short: a row there still shows and takes clicks.
    private func isInViewport(_ id: String) -> Bool {
        let offset = scrollView.contentView.bounds.origin.y
        guard let frame = model.frame(of: id), !model.isWithheld(id) else { return false }
        return frame.maxY > offset && frame.minY < offset + model.viewportHeight
    }

    /// A turn's row, a group or a message opening or closing, when the reader
    /// can see its row. A reader following the bottom keeps following through
    /// a close, or if what opens is the newest thing in the list. Otherwise
    /// the row holds still, and an opening then scrolls only as far as it
    /// takes to show all it opened (`ChatToggleScroll`).
    func toggle(rowID: String, turnKey: String?, isExpanding: Bool) {
        pendingToggle = nil
        toggledItem = nil
        jumpsIntoNextBuild = false
        // Only the scroll that shows what a row opened keeps the memory.
        let showsOpenedRow = interruptedFollow != nil && !isExpanding
        if case .itemOffset(let id, _)? = animator.scroll?.target, id == rowID || showsOpenedRow {
            animator.cancelScroll()
            easedOffset = nil
        }
        guard easedOffset == nil, isInViewport(rowID) else { return }
        pendingToggle = PendingToggle(
            rowID: rowID, turnKey: turnKey, isExpanding: isExpanding, previousIDs: Set(inputs.pieces.map(\.id))
        )
        if !isFollowing, !isReturningToBottom { hold(pieceID: rowID, overridingFollow: true) }
    }

    /// Decides, from the pieces a toggle's rebuild brings, whether the reader
    /// keeps following. Runs before those pieces are laid out.
    private func settleToggle() {
        guard let toggle = pendingToggle, let rowIndex = inputs.pieces.firstIndex(where: { $0.id == toggle.rowID }) else { return }
        let messageIsExpanded = inputs.pieces[rowIndex].content.isExpandedMessage
        // A one-paragraph message only clips as it closes, so no row leaves.
        guard messageIsExpanded.map({ $0 == toggle.isExpanding }) ?? (Set(inputs.pieces.map(\.id)) != toggle.previousIDs) else { return }
        pendingToggle = nil
        let end = ChatToggleScroll.itemEnd(
            after: rowIndex, in: inputs.pieces, turnKey: toggle.turnKey, previousIDs: toggle.previousIDs
        )
        if toggle.isExpanding {
            if isFollowing || isReturningToBottom {
                guard !ChatToggleScroll.endsAtBottom(end, in: inputs.pieces) else { return }
                hold(pieceID: toggle.rowID, overridingFollow: true)
            }
            toggledItem = (toggle.rowID, inputs.pieces[end].id)
        } else if !isFollowing {
            let remaining = inputs.pieces.enumerated()
                .filter { $0.offset <= end || toggle.previousIDs.contains($0.element.id) }
                .map(\.element.id)
            var closing = ClosingRow(remaining: Set(remaining + [Self.leadingInsetID, Self.dockID]))
            if messageIsExpanded != nil,
               let tail = inputs.pieces[..<rowIndex].last(where: { $0.collapsedTail != nil && model.index(of: $0.id) != nil })?.id {
                let offset = scrollView.contentView.bounds.origin.y
                closing.initialTailDistance = offset - model.slotTop(of: tail)
                closing.foldedTail = (tail, closing.initialTailDistance - vanishingHeight(from: tail, to: toggle.rowID, above: offset))
            }
            holdReader(on: toggle.rowID)
            if interruptedFollow != nil, let tail = closing.foldedTail { readerAnchor = tail }
            closingRow = closing
        }
    }

    /// How much of the height above `offset` leaves with the rows between two
    /// pieces that go at once, without a departure to close it.
    private func vanishingHeight(from first: String, to last: String, above offset: CGFloat) -> CGFloat {
        guard let start = model.index(of: first), let end = model.index(of: last), start < end else { return 0 }
        let staying = Set(inputs.pieces.map(\.id))
        return (start + 1..<end).reduce(0) { height, index in
            let id = model.id(at: index)
            guard !staying.contains(id), departing[id] == nil else { return height }
            let top = model.slotTop(of: id)
            return height + max(0, min(offset, model.slotTop(of: model.id(at: index + 1))) - top)
        }
    }

    /// Whether a row the reader closed is taking them back to the bottom.
    private var isReturningToBottom: Bool { closingRow != nil && interruptedFollow != nil }

    /// Follows the bottom again once a row has closed, for a reader whom
    /// something they opened stopped, or whom the close leaves there. The
    /// first pass decides which row holds still until then, and nothing
    /// changes it after. Content that arrived meanwhile scrolls into view.
    /// Returns whether the reader is now held or following somewhere else.
    private func followOnceClosed() -> Bool {
        guard let closing = closingRow else { return false }
        guard !isFollowing, easedOffset == nil, pendingJump == nil, pendingText == nil, let row = readerAnchor else {
            closingRow = nil
            return false
        }
        let decides = interruptedFollow == nil
        if decides {
            guard let held = anchorEndingOnScreen(closing, row: row) else {
                closingRow = nil
                return false
            }
            readerAnchor = held
            interruptedFollow = 0
        }
        guard let anchor = readerAnchor, let distanceToKeep = interruptedFollow else { return false }
        let hasClosed = departing.isEmpty
            && closing.foldedTail.map { model.displayHeight(of: $0.id) == model.targetHeight(of: $0.id) } ?? true
        // Not `resolvedOffset()`, which never goes past the end.
        let distance = model.maxOffset - (model.slotTop(of: anchor.id) + anchor.distance)
        let isAtBottom = distance <= distanceToKeep + 0.5
        guard isAtBottom || hasClosed else { return decides }
        closingRow = nil
        if isAtBottom {
            land(.bottom)
            followDistance = min(distanceToKeep, max(0, distance))
        } else {
            scroll(to: .bottom, animated: true)
        }
        requestFollowUpPass()
        return true
    }

    /// The clip that shortens a closing message's faded piece, and its images
    /// shrinking, which the rows themselves report too late to place the rows
    /// below them in the same pass.
    private func measureFoldedTail() {
        guard let closing = closingRow, !closing.hasMeasuredTail, let tail = closing.foldedTail?.id,
              let host = hosts[tail], let item = items[tail], host.width == model.measurementWidth else { return }
        closingRow?.hasMeasuredTail = true
        report(id: tail, height: naturalHeight(of: item, id: tail, in: host), width: host.width, generation: host.generation)
        guard case .piece(let piece) = item else { return }
        for images in inputs.pieces where images.messageID == piece.messageID {
            guard case .imageGroup = images.content, let host = hosts[images.id], let item = items[images.id],
                  host.width == model.measurementWidth else { continue }
            report(id: images.id, height: naturalHeight(of: item, id: images.id, in: host), width: host.width, generation: host.generation)
        }
    }

    /// What to hold still so that the shorter list ends on screen, or nil if
    /// it wouldn't. The faded piece comes first: holding the toggle row would
    /// leave the reader as far above the bottom as the message was long. It
    /// counts only for a reader who can see it as they close, with the toggle
    /// row still showing after. One further down the message keeps that row
    /// under the pointer.
    private func anchorEndingOnScreen(
        _ closing: ClosingRow, row: (id: String, distance: CGFloat)
    ) -> (id: String, distance: CGFloat)? {
        guard measureEnd(after: row.id, among: closing.remaining) else { return nil }
        func settled(_ id: String) -> (top: CGFloat, maxOffset: CGFloat)? {
            model.settledPosition(of: id, among: closing.remaining, isMeasured: hasCurrentHeight)
        }
        guard let settledRow = settled(row.id) else { return nil }
        if let tail = closing.foldedTail, let settledTail = settled(tail.id) {
            let foldedBottom = model.topInset(of: tail.id) + model.targetHeight(of: tail.id) - closing.initialTailDistance
            if foldedBottom > inputs.leadingInset + 0.5,
               settledTail.top + tail.distance >= settledTail.maxOffset - 0.5,
               settledRow.top >= settledRow.maxOffset + inputs.leadingInset {
                return tail
            }
        }
        return settledRow.top + row.distance >= settledRow.maxOffset - 0.5 ? row : nil
    }

    /// Measures the rows from `rowID` to the end, which can be past the
    /// realized window, or have heights from before the pane or the font
    /// changed. Returns false once they fill the viewport.
    private func measureEnd(after rowID: String, among remaining: Set<String>) -> Bool {
        guard let row = model.index(of: rowID) else { return false }
        var height: CGFloat = 0
        for id in Array(model.ids[row...]) where remaining.contains(id) {
            if hosts[id] == nil, let item = items[id] { realize(id: id, item: item) }
            if id != rowID { height += model.targetHeight(of: id) }
            guard height <= model.viewportHeight else { return false }
        }
        return true
    }

    /// A row's height goes stale once its host is freed: the width, the font
    /// or the row's own text can change with nothing to measure it again. The
    /// dock comes after content that arrived meanwhile, which can keep it from
    /// having a host.
    private func hasCurrentHeight(_ id: String) -> Bool {
        guard id != Self.dockID else { return model.hasMeasurement(id) }
        return hosts[id]?.width == model.measurementWidth
    }

    /// Scrolls what a toggle opened into view, again as its rows measure.
    private func keepToggledItemInView() {
        guard let item = toggledItem else { return }
        guard model.index(of: item.rowID) != nil, model.index(of: item.endID) != nil, model.viewportHeight > 0 else {
            toggledItem = nil
            return
        }
        // A scroll already under way to the row is where it is headed, which
        // rows still opening may not leave room for yet.
        let current: CGFloat = if case let .itemOffset(id, distance)? = animator.scroll?.target, id == item.rowID {
            distance
        } else {
            (animator.scroll.map { resolve($0.target) } ?? scrollView.contentView.bounds.origin.y) - model.slotTop(of: item.rowID)
        }
        let desired = ChatToggleScroll.distance(
            current: current,
            itemHeight: model.targetSpan(from: item.rowID, through: item.endID),
            viewport: model.viewportHeight,
            leadingInset: inputs.leadingInset,
            trailingInset: inputs.trailingInset
        )
        if desired == -inputs.leadingInset || model.allMeasured(from: item.rowID, through: item.endID) { toggledItem = nil }
        guard abs(desired - current) > 0.5 else { return }
        // Lands once the rows are open: landing while the list is still
        // short would read as the bottom.
        let interrupted = interruptedFollow
        scroll(to: .itemOffset(item.rowID, distance: desired), animated: true, duration: max(0.3, openingRemaining))
        if !isFollowing { interruptedFollow = interrupted }
    }

    /// Sets the follow state a finished scroll leaves behind.
    private func land(_ target: ChatListScrollTarget) {
        // Whatever follows the pinned prompt is on screen and measured by
        // the time the scroll lands.
        pendingPin = nil
        switch target {
        case .bottom:
            isFollowing = true
            followDistance = 0
            interruptedFollow = nil
            readerAnchor = nil
            setDetached(false)
        case let .item(id):
            isFollowing = false
            // Lands below whatever floats over the list's top edge.
            readerAnchor = (id: id, distance: -inputs.leadingInset)
        case let .itemOffset(id, distance):
            if var target = pendingText, target.pieceID == id, target.isRefining {
                target.landedAt = CACurrentMediaTime()
                pendingText = target
                // For a `Text` that laid out before the scroll landed, which
                // reports nothing new.
                AfterCommit.perform { [weak self] in self?.refineTextReveal(target) }
            }
            if resolve(target) >= model.maxOffset {
                land(.bottom)
                return
            }
            isFollowing = false
            followDistance = 0
            readerAnchor = (id: id, distance: distance)
        case .offset:
            let destination = resolve(target)
            if destination >= model.maxOffset {
                land(.bottom)
                return
            }
            isFollowing = false
            followDistance = 0
            readerAnchor = model.readerAnchor(offset: destination)
        }
        Log.chatList.info("landed \(String(describing: target), privacy: .public) at \(Int(self.scrollView.contentView.bounds.origin.y)) follow=\(Int(self.model.maxOffset))")
    }

    // MARK: - Scroll events

    @objc private func clipBoundsChanged() {
        #if DEBUG
        SwitchLatencyProbe.time("clipBoundsChanged") { clipBoundsChangedNow() }
        #else
        clipBoundsChangedNow()
        #endif
        updatePointerAfterScroll()
    }

    private func clipBoundsChangedNow() {
        guard !isOwnScroll, !isLayingOut else { return }
        let clip = scrollView.contentView
        // A size change is geometry, not intent; the pass it schedules
        // re-resolves the offset from the state the reader already has.
        guard clip.bounds.height == model.viewportHeight, rowWidth(in: clip) == model.measurementWidth,
              model.viewportHeight > 0 else {
            documentView.needsLayout = true
            return
        }
        // Moving the list into a window posts a bounds change with the
        // offset unchanged, after the content under it may have moved.
        let offset = clip.bounds.origin.y
        guard offset != lastPlacedOffset else {
            documentView.needsLayout = true
            return
        }
        // Anything else not written by a layout pass is the reader's: a
        // wheel, a momentum tail, a keyboard page.
        animator.cancelScroll()
        easedOffset = nil
        pendingPin = nil
        pendingJump = nil
        pendingText = nil
        jumpsIntoNextBuild = false
        pendingRestore = nil
        toggledItem = nil
        closingRow = nil
        interruptedFollow = nil
        lastPlacedOffset = offset
        let distance = max(0, model.maxOffset - offset)
        isFollowing = ChatScrollAnchor.shouldAutoScroll(distanceFromBottom: distance)
        followDistance = isFollowing ? distance : 0
        readerAnchor = isFollowing ? nil : model.readerAnchor(offset: offset)
        setDetached(ChatScrollAnchor.isDetached(distanceFromBottom: distance, wasDetached: isDetached))
        lastResolvedOffset = resolvedOffset()
        documentView.needsLayout = true
    }

    @objc private func clipFrameChanged() {
        documentView.needsLayout = true
    }

    private func setDetached(_ detached: Bool) {
        guard detached != isDetached else { return }
        isDetached = detached
        let callback = onDetachedChange
        DispatchQueue.main.async { callback(detached) }
    }

    // MARK: - Measurement

    private func report(id: String, height: CGFloat, width: CGFloat, generation: Int) {
        guard let host = hosts[id], host.generation == generation else { return }
        if model.targetHeight(of: id) == height, model.hasMeasurement(id) { return }
        pendingMeasurements.removeAll { $0.id == id }
        pendingMeasurements.append(Measurement(id: id, height: height, width: width, generation: generation))
        documentView.needsLayout = true
    }

    // MARK: - Animation

    /// The rows land in their new column at once; this slides the document's
    /// layer in from where the old column centered them. The render server
    /// interpolates it, so the slide costs the main thread nothing past the
    /// one relayout, and an additive animation per change lets a reversal
    /// mid-slide carry on from where the rows are.
    private func slideFromPreviousColumn(by distance: CGFloat) {
        guard distance != 0, let layer = documentView.layer else { return }
        let animation = CABasicAnimation(keyPath: "bounds.origin.x")
        animation.isAdditive = true
        animation.fromValue = -distance
        animation.toValue = 0
        animation.duration = 0.22
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: Self.columnSlidePrefix + UUID().uuidString)
    }

    private func tick(at now: TimeInterval) {
        #if DEBUG
        SwitchLatencyProbe.time("animatorTick") { tickNow(at: now) }
        #else
        tickNow(at: now)
        #endif
    }

    private func tickNow(at now: TimeInterval) {
        lastFrame = now
        for (key, ease) in animator.eases where folds[key] == nil {
            let value = ease.value(at: now)
            if key == Self.insetEaseKey {
                model.trailingInset = value
            } else if let id = Self.gapEaseID(key) {
                let gap = model.displayTopInset(of: id)
                model.setGapOffset(value, for: id)
                if readerAnchor?.id == id { keepReader(pastGap: gap) }
            } else if let host = hosts[key] {
                model.setDisplayHeight(value, for: key)
                host.state.containerHeight = value
                if arriving.contains(key) {
                    setOpacity(ease.progress(at: now), of: key, host)
                } else if let departure = departing[key] {
                    let progress = ease.progress(at: now)
                    setOpacity(departure.hidesAtOnce ? 0 : 1 - progress, of: key, host)
                }
            } else {
                model.setDisplayHeight(value, for: key)
            }
        }
        // After the gaps, which a run shares out around its summary row.
        for key in Array(folds.keys) {
            folds[key]?.elapsed = animator.eases[key]?.elapsed(at: now) ?? 1
            applyFold(key, at: now)
        }
        if let scroll = animator.scroll {
            let progress = scroll.progress(at: now)
            let destination = resolve(scroll.target)
            easedOffset = scroll.from + (destination - scroll.from) * progress
            if scroll.isFinished(at: now) {
                land(scroll.target)
                easedOffset = nil
            }
        }
        var departed = false
        for key in animator.eases.keys where animator.eases[key]!.isFinished(at: now) {
            if let run = folds[key] {
                finishFold(key, at: now)
                if !run.isOpening { departed = true }
                continue
            }
            finishArrival(key)
            if departing.removeValue(forKey: key) != nil { departed = true }
        }
        animator.prune(at: now)
        // Dropped from the items, which frees the host.
        if departed { _ = rebuildItems(previous: inputs.pieces) }
        documentView.needsLayout = true
        documentView.layoutSubtreeIfNeeded()
    }

    /// Runs the frame that ends every animation in flight, so a test need
    /// not race the display link for the main thread.
    func finishAnimations() {
        tick(at: .infinity)
    }

    /// Runs the frame at `now`, so a test can stop partway through.
    func runAnimationFrame(at now: TimeInterval) {
        tick(at: now)
    }

    var realizedIDs: Set<String> { Set(hosts.keys) }
    func opacity(of id: String) -> CGFloat? { hosts[id].map(shownOpacity) }
    /// The opacity of the row's host, wash and all.
    func hostOpacity(of id: String) -> CGFloat? { hosts[id]?.view.alphaValue }
    func hostFrame(of id: String) -> CGRect? { hosts[id]?.view.frame }
    /// Where the layout puts a row, which a pass skipped over its budget
    /// has yet to move its host to.
    func layoutFrame(of id: String) -> CGRect? { model.frame(of: id) }
    func isWithheld(_ id: String) -> Bool { model.isWithheld(id) }
    func displayHeight(of id: String) -> CGFloat { model.displayHeight(of: id) }
    func displayGap(of id: String) -> CGFloat { model.displayTopInset(of: id) }
    var isEasingGaps: Bool { animator.eases.keys.contains { $0.hasPrefix(Self.gapEasePrefix) } }
    func containerHeight(of id: String) -> CGFloat? { hosts[id]?.state.containerHeight }
    func heightEase(of id: String) -> ChatListAnimator.Ease? { animator.eases[id] ?? foldOfRow[id].flatMap { animator.eases[$0] } }
    func foldContentTop(of id: String) -> CGFloat? { hosts[id]?.state.foldContentTop }
    func clipsContent(of id: String) -> Bool? { hosts[id]?.state.clipsContent }
    func isInFoldRun(_ id: String) -> Bool { foldOfRow[id] != nil }
    var pinnedID: String? { model.anchorID }
    var slack: CGFloat { model.slack }
    var awaitedJump: String? { pendingJump }
    var awaitedTextReveal: String? { pendingText?.pieceID }

    /// Feeds a measurement in as if the row reported it.
    func reportMeasurement(_ height: CGFloat, for id: String) {
        guard let host = hosts[id] else { return }
        report(id: id, height: height, width: model.measurementWidth, generation: host.generation)
    }
    /// Every row built since the list was created, freed or not.
    private(set) var realizations = 0

    private var foldsMove: Bool {
        inputs.animate && model.viewportHeight > 0 && documentView.window != nil
            && !reducesMotion
    }

    /// A working indicator that leaves while showing fades and collapses
    /// rather than vanishing, which would jump everything below it. So do
    /// the rows of an agent or user message collapsing, whose toggle row
    /// stays, and the work a turn still on screen folds away, behind its
    /// toggle row or one of its groups.
    private func startDepartures(from previous: [ChatPiece], staying next: [String: Item]) {
        guard inputs.animate, model.viewportHeight > 0, documentView.window != nil else { return }
        let foldsMove = foldsMove
        let handedOver = Set(inputs.handoffs.values)
        let shownTurns = Set(inputs.pieces.lazy.compactMap(\.turnKey))
        var survivor: String?
        lazy var keptBubbles = Set(next.values.compactMap { item -> String? in
            guard case .piece(let piece) = item, piece.wash.isBubble else { return nil }
            return Self.bubbleKey(of: piece)
        })
        for (index, piece) in previous.enumerated() {
            if next[piece.id] != nil {
                survivor = piece.id
                continue
            }
            guard !handedOver.contains(piece.id) else { continue }
            let isIndicator = piece.content.isActivityIndicator
            let isFold = foldsMove && piece.agentMessageKey.map { next[ChatPieceSplitter.agentMessageToggleID($0)] != nil } == true
                || foldsMove && piece.role == .user && next[ChatPieceSplitter.userMessageToggleID(piece.messageID)] != nil
                || foldsMove && piece.turnKey.map(shownTurns.contains) == true
            guard isIndicator || isFold, hosts[piece.id] != nil, departing[piece.id] == nil else { continue }
            var departure = Departure(piece: piece, after: survivor, order: index, isFold: isFold)
            // The offset still belongs to the pieces the list is leaving.
            departure.hiddenSpan = max(scrollView.contentView.bounds.origin.y - model.slotTop(of: piece.id), 0)
            let gap = model.displayTopInset(of: piece.id)
            let isOpening = foldOfRow[piece.id] != nil
            departure.gap = isOpening ? Self.outerGap(of: piece) : gap
            departure.height = isOpening ? model.targetHeight(of: piece.id) : model.displayHeight(of: piece.id)
            departure.drawn = .init(
                height: gap + model.displayHeight(of: piece.id),
                contentTop: gap + (hosts[piece.id]?.state.foldContentTop ?? 0),
                opacity: hosts[piece.id].map(shownOpacity) ?? 1
            )
            departing[piece.id] = departure
            if isFold, piece.wash.isBubble, keptBubbles.contains(Self.bubbleKey(of: piece)) {
                fadesInsideBubble.insert(piece.id)
            }
        }
    }

    /// Which bubble a piece belongs to: another agent's message inside a
    /// user message is a bubble of its own.
    private static func bubbleKey(of piece: ChatPiece) -> String { piece.agentMessageKey ?? piece.messageID }

    /// Whether `piece` arrives in a bubble already on screen, beside a row
    /// of it that is neither arriving nor leaving.
    private func arrivesInShownBubble(_ piece: ChatPiece) -> Bool {
        guard piece.wash.isBubble else { return false }
        let key = Self.bubbleKey(of: piece)
        return hosts.keys.contains { id in
            guard id != piece.id, !arriving.contains(id), departing[id] == nil,
                  case .piece(let other)? = items[id] else { return false }
            return other.wash.isBubble && Self.bubbleKey(of: other) == key
        }
    }

    private func setOpacity(_ opacity: CGFloat, of id: String, _ host: Host) {
        if fadesInsideBubble.contains(id) {
            if host.view.alphaValue != 1 { host.view.alphaValue = 1 }
            if host.state.contentOpacity != opacity { host.state.contentOpacity = opacity }
        } else {
            host.view.alphaValue = opacity
        }
    }

    private func shownOpacity(of host: Host) -> CGFloat { host.state.contentOpacity ?? host.view.alphaValue }

    private func resetOpacity(of host: Host) {
        host.view.alphaValue = 1
        if host.state.contentOpacity != nil { host.state.contentOpacity = nil }
    }

    /// Where a fold's row goes, from the pieces the list now holds: the
    /// summary row right above or below it, else the side its turn's row is
    /// on. An agent message closes up under what is left of it.
    private func foldEdge(of piece: ChatPiece, after: String?) -> (edge: ChatFoldRun.Edge, summary: String?) {
        guard piece.agentMessageKey == nil, let turnKey = piece.turnKey else { return (.above, nil) }
        let above = after.flatMap { id in inputs.pieces.firstIndex { $0.id == id } }
        if let above, inputs.pieces[above].turnKey == turnKey, inputs.pieces[above].content.isFoldSummary { return (.above, nil) }
        let below = above.map { $0 + 1 } ?? 0
        guard below < inputs.pieces.count else { return (.above, nil) }
        let next = inputs.pieces[below]
        if next.turnKey == turnKey, next.content.isFoldSummary { return (.below, next.id) }
        let toggle = ChatTurnCollapse.toggleID(turnKey)
        return (inputs.pieces[below...].contains { $0.id == toggle } ? .below : .above, nil)
    }

    /// Gathers the rows starting to fold into runs. The part above the
    /// viewport closes before the first frame, where nobody sees it: a
    /// list pinned to the bottom would otherwise bring what is left of it
    /// into view beside rows that are still closing.
    private func closingRuns(
        of starting: [String: Departure], gaps: [String: CGFloat]
    ) -> [ChatFoldRun] {
        let count = starting.values.count(where: \.isFold)
        var groups: [String?: [Departure]] = [:]
        for departure in starting.values where departure.isFold {
            groups[departure.after.flatMap { items[$0] == nil ? nil : $0 }, default: []].append(departure)
        }
        return groups.map { after, group in
            let group = group.sorted { $0.order < $1.order }
            var rows: [ChatFoldRun.Row] = []
            var drawn: [ChatFoldRun.Frame?] = []
            for departure in group {
                var frame = departure.drawn
                let hidden = min(departure.hiddenSpan, frame.height)
                frame.height -= hidden
                frame.contentTop -= hidden
                rows.append(.init(id: departure.piece.id, gap: departure.gap, height: departure.height, hidden: hidden))
                drawn.append(frame)
                keepReader(closing: hidden, of: departure.piece.id)
            }
            let piece = group[0].piece
            var (edge, summary) = foldEdge(of: piece, after: after)
            if rows.reduce(0, { $0 + $1.visible }) < 1 { edge = .above }
            var run = ChatFoldRun(edge: edge, isOpening: false, rows: rows, count: count, drawn: drawn)
            if run.edge == .below, let summary { run.summary = (summary, gaps[summary] ?? 0) }
            return run
        }
    }

    /// The runs of pieces the summary row the reader just expanded brings
    /// back, those still folding away included. Rows any other summary row
    /// opens arrive the plain way, so a setting that opens every turn moves
    /// nothing. A jump opens only the rows still folding away, and needs
    /// the rest in place.
    ///
    /// A folded message opens the same way, from the piece that carried its
    /// fade, or the last of the two that split it: that piece leads the run
    /// and grows out of its clip, so the message reads as one wipe down to
    /// its toggle row. Returns how each such piece was drawn as the run
    /// began.
    private func openingPieces(
        previous: [ChatPiece], returned: Set<String>, toggled: String?
    ) -> (runs: [[ChatPiece]], openers: [String: ChatFoldRun.Frame]) {
        guard !previous.isEmpty else { return ([], [:]) }
        let toggled = isJumping ? nil : toggled
        var before: [String: ChatPiece] = [:]
        for piece in previous { before[piece.id] = piece }
        var runs: [[ChatPiece]] = []
        var openers: [String: ChatFoldRun.Frame] = [:]
        var run: [ChatPiece] = []
        var opens: ((ChatPiece) -> Bool)?
        var opensOneRun = false
        // A folded message keeps its images, which split what it hides into
        // several runs.
        var openingMessage: String?
        func flush() {
            if !run.isEmpty { runs.append(run) }
            run = []
        }
        for piece in inputs.pieces {
            let arrives = before[piece.id] == nil && inputs.handoffs[piece.id] == nil && opens?(piece) == true
            if returned.contains(piece.id) || arrives {
                run.append(piece)
                continue
            }
            flush()
            if opensOneRun, openingMessage == nil || Self.messageFoldKey(of: piece) != openingMessage { opens = nil }
            if piece.id == toggled, piece.content.isExpandedFoldSummary, let was = before[piece.id],
               !was.content.isExpandedFoldSummary {
                let turnKey = piece.turnKey
                opens = { $0.turnKey == turnKey }
                if case .turnGroup = piece.content { opensOneRun = true } else { opensOneRun = false }
                openingMessage = nil
            } else if !isJumping, let key = Self.messageFoldKey(of: piece), piece.collapsedTail == nil,
                      let tail = before[piece.id]?.collapsedTail, tail.part != .upper {
                opens = { Self.messageFoldKey(of: $0) == key }
                opensOneRun = true
                openingMessage = key
                if let host = hosts[piece.id] {
                    openers[piece.id] = .init(
                        height: model.displayHeight(of: piece.id), contentTop: host.state.foldContentTop ?? 0,
                        opacity: shownOpacity(of: host)
                    )
                    run = [piece]
                }
            }
        }
        flush()
        return (runs, openers)
    }

    /// The key a folded agent or user message keeps its state under, shared
    /// by every piece it folds.
    private static func messageFoldKey(of piece: ChatPiece) -> String? {
        if let key = piece.agentMessageKey { return "agent:" + key }
        return piece.role == .user && piece.turnKey == nil ? "user:" + piece.messageID : nil
    }

    /// How many of `pieces` open in motion: enough to fill the viewport, and
    /// few enough that opening costs no more rows than it shows. The rest
    /// wait out of sight past the viewport's edge until those are open.
    private func movingRange(of pieces: [ChatPiece]) -> Range<Int> {
        var height: CGFloat = 0
        var count = 0
        for piece in isFollowing ? pieces.reversed() : pieces where height < 1.5 * model.viewportHeight {
            height += Self.outerGap(of: piece) + model.targetHeight(of: piece.id)
            count += 1
        }
        count = min(count, 90)
        return isFollowing ? pieces.count - count..<pieces.count : 0..<count
    }

    private var isJumping: Bool { pendingJump != nil || pendingText != nil || jumpsIntoNextBuild }

    private func openingRuns(
        of openings: [[ChatPiece]], drawn: [String: ChatFoldRun.Frame], openers: Set<String>
    ) -> [ChatFoldRun] {
        for id in openers { measureOpener(id) }
        // A jump's target may be any of the rows, so none waits unrealized.
        // Rows still drawn from a fold are all realized already.
        let moving = openings.map { isJumping ? $0.indices : movingRange(of: $0) }
        let count = moving.reduce(0) { $0 + $1.count }
        return zip(openings, moving).map { pieces, moving in
            let opener = pieces.first.flatMap { openers.contains($0.id) ? $0.id : nil }
            var run = ChatFoldRun(
                edge: .above, isOpening: true,
                rows: pieces[moving].map {
                    .init(id: $0.id, gap: $0.id == opener ? 0 : Self.outerGap(of: $0), height: model.targetHeight(of: $0.id))
                },
                count: count, drawn: pieces[moving].map { drawn[$0.id] }
            )
            // An opener left out of the moving rows is on screen, so it grows
            // on its own rather than waiting.
            let firstWaiting = opener != nil && moving.lowerBound > 0 ? 1 : 0
            run.waiting = (pieces[firstWaiting..<moving.lowerBound] + pieces[moving.upperBound...]).map(\.id)
            if moving.contains(0) {
                run.opener = opener
            } else if let opener {
                animateHeight(of: opener, from: model.displayHeight(of: opener), to: model.targetHeight(of: opener))
            }
            return run
        }
    }

    /// Lays an opener out again with its clip gone, so its run opens to its
    /// real height rather than taking it in partway.
    private func measureOpener(_ id: String) {
        guard let host = hosts[id], let item = items[id] else { return }
        let measured = naturalHeight(of: item, id: id, in: host)
        model.setTargetHeight(measured, for: id, width: model.measurementWidth, generation: host.generation)
    }

    /// The height the row's content takes, whatever height it is drawn at.
    private func naturalHeight(of item: Item, id: String, in host: Host) -> CGFloat {
        let drawnHeight = host.state.containerHeight
        host.state.containerHeight = nil
        host.view.rootView = makeRoot(for: item, id: id, state: host.state, generation: host.generation)
        defer { host.state.containerHeight = drawnHeight }
        return naturalHeight(of: host.view)
    }

    private static func outerGap(of piece: ChatPiece) -> CGFloat { piece.paysInsetOutside ? piece.topInset : 0 }

    private func begin(_ run: ChatFoldRun) {
        foldCount += 1
        let key = Self.foldPrefix + String(foldCount)
        folds[key] = run
        animator.ease(key, from: 0, to: 1, duration: run.duration / foldSpeed, curve: .linear)
        for row in run.rows where run.isOpening && row.id != run.opener {
            if case .piece(let piece)? = items[row.id], arrivesInShownBubble(piece) { fadesInsideBubble.insert(row.id) }
        }
        for row in run.rows {
            foldOfRow[row.id] = key
            animator.cancelEase(row.id)
            animator.cancelEase(Self.gapEasePrefix + row.id)
            // The run's heights carry the rows' gaps.
            model.setGapOffset(run.isOpening ? -row.gap : 0, for: row.id)
            if run.isOpening {
                consumedArrivals.insert(row.id)
            } else {
                departing[row.id]?.isCollapsing = true
                if arriving.contains(row.id), hosts[row.id].map(shownOpacity) == 0 { departing[row.id]?.hidesAtOnce = true }
            }
            arriving.remove(row.id)
            guard let host = hosts[row.id], let item = items[row.id] else { continue }
            host.view.rootView = makeRoot(for: item, id: row.id, state: host.state, generation: host.generation)
            applyClipping(for: item, view: host.view, state: host.state)
        }
        for id in run.waiting {
            foldOfRow[id] = key
            consumedArrivals.insert(id)
            animator.cancelEase(Self.gapEasePrefix + id)
            free(id, force: true)
        }
        model.setWithheld(true, for: run.waiting)
        applyFold(key, at: CACurrentMediaTime())
    }

    /// Moves rows still leaving after a row that comes back, which left
    /// after the same piece they did, so they keep their place below it.
    private func keepOrderPastReturningRows(_ next: [String: Item]) {
        let returning = departing.values.filter { next[$0.piece.id] != nil }
        guard !returning.isEmpty else { return }
        // Where each still sits in the list the last build laid out.
        func position(_ departure: Departure) -> Int { model.index(of: departure.piece.id) ?? departure.order }
        for (id, departure) in departing where next[id] == nil {
            let above = returning.filter { $0.after == departure.after && position($0) < position(departure) }
            guard let nearest = above.max(by: { position($0) < position($1) }) else { continue }
            departing[id]?.leftAfter = departure.leftAfter + [departure.after]
            departing[id]?.after = nearest.piece.id
        }
    }

    /// Ends at once each run folding into a summary row from above that now
    /// opens, since the row's work opens below it. Returns the run's rows
    /// that stay, to open from the row like any other, and how each was
    /// drawn when the row opened with no toggle to open them from.
    private func endFoldsIntoOpenedRows(
        _ next: [String: Item], inMotion: Bool, toggled: String?
    ) -> (ended: Set<String>, drawn: [String: ChatFoldRun.Frame]) {
        var ended: Set<String> = []
        var drawn: [String: ChatFoldRun.Frame] = [:]
        for (key, run) in folds where !run.isOpening {
            guard let summary = run.summary, case .piece(let piece)? = next[summary.id],
                  piece.content.isExpandedFoldSummary else { continue }
            let reverses = inMotion && summary.id != toggled
            for row in run.rows where reverses && next[row.id] != nil {
                guard let host = hosts[row.id] else { continue }
                drawn[row.id] = .init(
                    height: model.displayHeight(of: row.id), contentTop: host.state.foldContentTop ?? 0,
                    opacity: shownOpacity(of: host)
                )
            }
            finishFold(key, at: lastFrame ?? CACurrentMediaTime())
            for row in run.rows where next[row.id] != nil {
                ended.insert(row.id)
                guard drawn[row.id] == nil else { continue }
                model.setGapOffset(0, for: row.id)
                fadesInsideBubble.remove(row.id)
                hosts[row.id].map(resetOpacity)
            }
        }
        return (ended, drawn)
    }

    /// Draws a run where it stands.
    private func applyFold(_ key: String, at now: TimeInterval) {
        guard let run = folds[key] else { return }
        for (row, frame) in zip(run.rows, run.frames) {
            if model.displayHeight(of: row.id) != frame.height { model.setDisplayHeight(frame.height, for: row.id) }
            guard let host = hosts[row.id] else { continue }
            if host.state.containerHeight != frame.height { host.state.containerHeight = frame.height }
            if host.state.foldContentTop != frame.contentTop { host.state.foldContentTop = frame.contentTop }
            setOpacity(departing[row.id]?.hidesAtOnce == true ? 0 : frame.opacity, of: row.id, host)
        }
        guard let summary = run.summary, let first = run.rows.first else { return }
        // The gap above the summary row opens on the far side of the run, so
        // the rows meet the row itself rather than the space it will leave.
        let gap = summaryGap(of: summary.id, at: now)
        let near = min(summary.gap * (1 - run.closed), gap)
        setGap(near, of: summary.id)
        let far = model.displayTopInset(of: first.id)
        model.setGapOffset(gap - near, for: first.id)
        if first.hidden > 0, let anchor = readerAnchor, anchor.id == first.id {
            readerAnchor = (id: anchor.id, distance: anchor.distance + gap - near - far)
        }
    }

    /// The whole gap a summary row takes at `now`, on both sides of a run
    /// folding into it.
    private func summaryGap(of id: String, at now: TimeInterval) -> CGFloat {
        model.topInset(of: id) + (animator.value(of: Self.gapEasePrefix + id, at: now) ?? 0)
    }

    private func setGap(_ gap: CGFloat, of id: String) {
        let before = model.displayTopInset(of: id)
        model.setGapOffset(gap - model.topInset(of: id), for: id)
        if readerAnchor?.id == id { keepReader(pastGap: before) }
    }

    /// Leaves a run's rows as they are at its end: open and at rest, or
    /// ready to leave the list.
    private func finishFold(_ key: String, at now: TimeInterval) {
        guard let run = folds.removeValue(forKey: key) else { return }
        animator.cancelEase(key)
        for row in run.rows where foldOfRow[row.id] == key {
            foldOfRow[row.id] = nil
            if run.isOpening { rest(row.id) } else { departing[row.id] = nil }
        }
        release(run, key)
        if let summary = run.summary { setGap(summaryGap(of: summary.id, at: now), of: summary.id) }
    }

    /// Gives the rows waiting on an opening run their place.
    private func release(_ run: ChatFoldRun, _ key: String) {
        let waiting = run.waiting.filter { foldOfRow[$0] == key }
        for id in waiting { foldOfRow[id] = nil }
        model.setWithheld(false, for: waiting)
    }

    private func rest(_ id: String) {
        model.setGapOffset(0, for: id)
        model.setDisplayHeight(model.targetHeight(of: id), for: id)
        guard let host = hosts[id] else { return }
        host.state.foldContentTop = nil
        host.state.containerHeight = inputs.animate ? model.targetHeight(of: id) : nil
        fadesInsideBubble.remove(id)
        resetOpacity(of: host)
        if let item = items[id] { applyClipping(for: item, view: host.view, state: host.state) }
    }

    /// Drops from each run the rows a rebuild took from it, such as those
    /// the reader's toggle turned around.
    private func pruneFolds() {
        for (key, run) in folds {
            var run = run
            let isOpening = run.isOpening
            let opener = run.opener
            run.reshape { rows in
                rows.removeAll { items[$0.id] == nil || (departing[$0.id] != nil) == isOpening }
                guard isOpening else { return }
                for index in rows.indices where rows[index].id != opener {
                    guard case .piece(let piece)? = items[rows[index].id] else { continue }
                    rows[index].gap = Self.outerGap(of: piece)
                }
            }
            if isOpening {
                for row in run.rows { model.setGapOffset(-row.gap, for: row.id) }
            }
            run.waiting.removeAll { id in
                guard items[id] == nil || foldOfRow[id] != key else { return false }
                if foldOfRow[id] == key { foldOfRow[id] = nil }
                return true
            }
            let kept = Set(run.rows.map(\.id))
            for row in folds[key]?.rows ?? [] where !kept.contains(row.id) { foldOfRow[row.id] = nil }
            folds[key] = run
            guard run.rows.isEmpty else { continue }
            folds[key] = nil
            animator.cancelEase(key)
            release(run, key)
            if let summary = run.summary { model.setGapOffset(0, for: summary.id) }
        }
    }

    /// How long the rows now opening still take.
    private var openingRemaining: TimeInterval {
        let now = CACurrentMediaTime()
        return folds.filter(\.value.isOpening).keys.compactMap { animator.eases[$0] }
            .map { $0.start + $0.duration - now }.max() ?? 0
    }

    /// The gap drawn above each of `next` before the list takes them. A row
    /// taking over from another starts from that row's gap, and one new to
    /// the list from none.
    private func shownGaps(of next: [ChatLayoutItem]) -> [String: CGFloat] {
        Dictionary(next.map { ($0.id, shownGap(of: $0.id)) }, uniquingKeysWith: { first, _ in first })
    }

    private func shownGap(of id: String) -> CGFloat {
        let id = handedOver(id)
        // Part of a summary row's gap is on the far side of the run folding
        // into it.
        let far = folds.values.first { $0.summary?.id == id }?.rows.first.map { model.displayTopInset(of: $0.id) }
        return model.displayTopInset(of: id) + (far ?? 0)
    }

    private func handedOver(_ id: String) -> String {
        model.index(of: id) == nil ? inputs.handoffs[id] ?? id : id
    }

    /// Opens or closes the gaps a fold changes on the fold's own curve, so
    /// its first frame moves nothing. A gap already easing carries on unless
    /// its end moved.
    private func easeGaps(
        of items: [ChatLayoutItem], from shown: [String: CGFloat],
        duration: TimeInterval, delay: TimeInterval, curve: ChatListAnimator.Curve
    ) {
        for item in items where departing[item.id] == nil {
            guard let gap = shown[item.id], abs(model.displayTopInset(of: item.id) - gap) > 0.01 else { continue }
            let offset = gap - item.topInset
            model.setGapOffset(offset, for: item.id)
            animator.ease(Self.gapEasePrefix + item.id, from: offset, to: 0, duration: duration, delay: delay, curve: curve)
        }
    }

    /// Moves the reader's anchor with the gap above its row, which was `gap`
    /// before it changed, when the viewport's top is below that gap, so the
    /// text there holds still. A departing row's height carries its gap.
    private func keepReader(pastGap gap: CGFloat) {
        guard let anchor = readerAnchor, anchor.distance > gap, departing[anchor.id] == nil else { return }
        readerAnchor = (id: anchor.id, distance: anchor.distance + model.displayTopInset(of: anchor.id) - gap)
    }

    /// The first row starting on or below the offset a scroll in flight has
    /// reached that stays through a rebuild, and where it starts.
    private func scrolledRow(staying next: [String: Item]) -> (id: String, top: CGFloat)? {
        guard let easedOffset, animator.scroll != nil else { return nil }
        return model.ids.lazy.map { (id: $0, top: self.model.slotTop(of: $0)) }
            .first { $0.top >= easedOffset && next[$0.id] != nil }
    }

    /// Moves a scroll in flight by as far as a rebuild moved the row it had
    /// reached, so what is on screen holds still, and carries on to its
    /// target from there.
    private func keepScroll(on row: (id: String, top: CGFloat)) {
        let shift = model.slotTop(of: row.id) - row.top
        guard abs(shift) > 0.01, let easedOffset, let scroll = animator.scroll else { return }
        let offset = easedOffset + shift
        self.easedOffset = offset
        var target = scroll.target
        if case let .offset(value) = target { target = .offset(value + shift) }
        animator.redirectScroll(to: target, passing: offset, destination: resolve(target))
    }

    /// Takes height closing above the viewport off the reader's anchor when
    /// it counts from that row or one above, so the rows on screen hold still.
    private func keepReader(closing height: CGFloat, of id: String) {
        guard height > 0, let row = model.index(of: id) else { return }
        if let tail = closingRow?.foldedTail, let index = model.index(of: tail.id), index <= row {
            closingRow?.foldedTail?.distance -= height
        }
        guard let anchor = readerAnchor, let anchored = model.index(of: anchor.id), anchored <= row else { return }
        readerAnchor = (id: anchor.id, distance: anchor.distance - height)
    }

    /// Fades an indicator out as its space closes.
    private func fadeOut(_ id: String) {
        guard let host = hosts[id], let departure = departing[id] else {
            departing[id] = nil
            return
        }
        departing[id]?.isCollapsing = true
        // Its height carries the gap from here on.
        animator.cancelEase(Self.gapEasePrefix + id)
        model.setGapOffset(0, for: id)
        if arriving.contains(id), shownOpacity(of: host) == 0 { departing[id]?.hidesAtOnce = true }
        finishArrival(id)
        if departing[id]?.hidesAtOnce == true { setOpacity(0, of: id, host) }
        model.setDisplayHeight(departure.drawn.height, for: id)
        host.state.containerHeight = departure.drawn.height
        host.state.foldContentTop = departure.drawn.contentTop
        applyClipping(for: .piece(departure.piece), view: host.view, state: host.state)
        animator.ease(id, from: departure.drawn.height, to: 0, duration: 0.2)
    }

    private func finishArrival(_ id: String) {
        guard arriving.remove(id) != nil else { return }
        if departing[id] == nil { fadesInsideBubble.remove(id) }
        hosts[id].map(resetOpacity)
    }

    /// The offset the current policy asks for, before clamping.
    private func resolvedOffset() -> CGFloat {
        if let easedOffset { return easedOffset }
        if isFollowing { return model.maxOffset - followDistance }
        if let readerAnchor { return model.offset(keeping: readerAnchor.id, distance: readerAnchor.distance) }
        return scrollView.contentView.bounds.origin.y
    }

    private func resolve(_ target: ChatListScrollTarget) -> CGFloat {
        switch target {
        case .bottom: model.maxOffset
        case let .item(id): max(0, min(model.slotTop(of: id) - inputs.leadingInset, model.maxOffset))
        case let .itemOffset(id, distance): max(0, min(model.slotTop(of: id) + distance, model.maxOffset))
        case let .offset(value): max(0, min(value, model.maxOffset))
        }
    }

    /// The width rows lay out at, so a resize past `bleedRowWidth` moves
    /// rows without measuring them again.
    /// A request made from inside `layout()` can land in the same display
    /// cycle, so a follow-up pass is asked for on the next run-loop turn.
    private func requestFollowUpPass() {
        guard !followUpPassScheduled else { return }
        followUpPassScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            followUpPassScheduled = false
            documentView.needsLayout = true
        }
    }

    private func rowWidth(in clip: NSClipView) -> CGFloat {
        min(columnWidth(in: clip), Dimensions(bodySize: inputs.chatFontSize).bleedRowWidth)
    }

    /// What the side reserve leaves of the clip view. Rows center in it.
    private func columnWidth(in clip: NSClipView) -> CGFloat {
        max(0, clip.bounds.width - inputs.sideReserve)
    }

    // MARK: - Layout

    /// One pass: measurements in, the window realized, one offset policy
    /// resolved, the document committed, the offset set, hosts placed.
    func layoutPass() {
        #if DEBUG
        SwitchLatencyProbe.time("layoutPass") { layoutPassNow() }
        #else
        layoutPassNow()
        #endif
    }

    private func layoutPassNow() {
        guard !isLayingOut else { return }
        passesThisTurn += 1
        if passesThisTurn == 1 {
            DispatchQueue.main.async { [weak self] in self?.passesThisTurn = 0 }
        }
        guard passesThisTurn <= Self.passBudgetPerTurn else {
            requestFollowUpPass()
            return
        }
        passesRun += 1
        isLayingOut = true
        defer { isLayingOut = false }

        let clip = scrollView.contentView
        let width = rowWidth(in: clip)
        let viewport = clip.bounds.height
        let widthChanged = width != model.measurementWidth
        model.measurementWidth = width
        model.viewportHeight = viewport

        measureFoldedTail()
        applyPendingMeasurements()
        keepToggledItemInView()
        if widthChanged, width > 0 { reestimateUnmeasured() }
        if width > 0 { remeasureStaleHosts(offset: clip.bounds.origin.y) }

        let actual = clip.bounds.origin.y
        if width > 0, viewport > 0 {
            // With no rows yet the scroll view's offset means nothing, so a
            // fresh list starts where its policy is headed, not at the top.
            let hasRows = hasRealizedRows
            // At a new width the old offset points at other rows, which would
            // be built only to be dropped again.
            let keepsOffset = hasRows && !widthChanged
            let start = keepsOffset ? actual : min(max(0, resolvedOffset()), model.maxOffset)
            realizeWindow(around: easedOffset ?? start)
        }

        var offset = commitOffset(in: clip, viewport: viewport)
        // The window was realized around the offset the pass started at. A
        // document that moved the offset — a long message collapsing, or
        // estimates under a chat that just mounted — would otherwise leave
        // rows at the new offset blank until something else asks for a pass;
        // the request below, made from inside layout, does not reliably bring
        // one. Realizing measures, which can move the offset again.
        func realizeWhereOffsetLanded() {
            for _ in 0..<3 {
                guard width > 0, viewport > 0, model.realizedRange(offset: offset) != lastRealizedRange else { break }
                realizeWindow(around: offset)
                offset = commitOffset(in: clip, viewport: viewport)
            }
        }
        realizeWhereOffsetLanded()
        if width > 0, remeasureStaleHosts(offset: offset) {
            offset = commitOffset(in: clip, viewport: viewport)
        }
        if width > 0, viewport > 0, model.realizedRange(offset: offset) != lastRealizedRange {
            requestFollowUpPass()
        }
        if viewport > 0, width > 0, followOnceClosed() {
            offset = commitOffset(in: clip, viewport: viewport)
            realizeWhereOffsetLanded()
        }
        lastPlacedOffset = clip.bounds.origin.y
        if !isFollowing, easedOffset == nil {
            let distance = max(0, model.maxOffset - offset)
            setDetached(ChatScrollAnchor.isDetached(distanceFromBottom: distance, wasDetached: isDetached))
        }

        let column = columnWidth(in: clip)
        #if DEBUG
        SwitchLatencyProbe.time("placeHosts") { placeHosts(column: column) }
        #else
        placeHosts(column: column)
        #endif
        publishVisibleIDs(offset: offset)
        logPass(offset: offset, viewport: viewport)
        if hasRealizedRows, let tabID = inputs.tabID { ContentReadiness.shared.noteRowsPlaced(tabID: tabID, owner: inputs.readinessOwner) }
        #if DEBUG
        if hasRealizedRows {
            SwitchLatencyProbe.noteRowsPlaced(tabID: inputs.tabID) { messageID in
                hosts.keys.contains { id in
                    if case .piece(let piece) = items[id] { return piece.messageID == messageID }
                    return false
                }
            }
        }
        #endif
    }

    private func placeHosts(column: CGFloat) {
        for (id, host) in hosts {
            guard let frame = model.frame(of: id) else { continue }
            let overhang = ChatListItemState.overhang
            let x = ((column - host.width) / 2).rounded(.down)
            host.view.frame = NSRect(x: x, y: frame.minY - overhang, width: host.width, height: frame.height + 2 * overhang)
        }
    }

    private var hasRealizedRows: Bool { hosts.keys.contains { $0 != Self.dockID } }

    /// Sizes the document and writes the offset the policy resolves, when
    /// that answer changed. Returns the offset the viewport is left at.
    private func commitOffset(in clip: NSClipView, viewport: CGFloat) -> CGFloat {
        let actual = clip.bounds.origin.y
        let desired = min(max(0, resolvedOffset()), model.maxOffset)
        let writes = easedOffset != nil || desired != lastResolvedOffset
        documentView.setFrameSize(NSSize(width: clip.bounds.width, height: max(model.totalHeight, viewport)))
        guard writes else { return actual }
        lastResolvedOffset = desired
        if actual != desired {
            isOwnScroll = true
            clip.scroll(to: NSPoint(x: 0, y: desired))
            scrollView.reflectScrolledClipView(clip)
            isOwnScroll = false
        }
        return desired
    }

    private var lastLog: TimeInterval = 0
    private var trailingLog: DispatchWorkItem?

    /// One line a second at most, plus the state a burst settled on, so a
    /// run with the screen off still leaves evidence of what the list did.
    private func logPass(offset: CGFloat, viewport: CGFloat) {
        let now = CACurrentMediaTime()
        guard now - lastLog > 1 else {
            trailingLog?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.logPass(offset: self.scrollView.contentView.bounds.origin.y, viewport: viewport)
            }
            trailingLog = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
            return
        }
        lastLog = now
        Log.chatList.info(
            "pass items=\(self.model.count) realized=\(self.hosts.count) pool=\(self.pool.count) offset=\(Int(offset)) follow=\(Int(self.model.maxOffset)) max=\(Int(self.model.maxOffset)) total=\(Int(self.model.totalHeight)) viewport=\(Int(viewport)) slack=\(Int(self.model.slack)) following=\(self.isFollowing) detached=\(self.isDetached) animating=\(self.animator.isAnimating)"
        )
    }

    private var lastRealizedRange = 0..<0

    private func applyPendingMeasurements() {
        let measurements = pendingMeasurements
        pendingMeasurements.removeAll()
        for m in measurements where departing[m.id] == nil {
            let hadMeasurement = model.hasMeasurement(m.id)
            let before = model.displayHeight(of: m.id)
            guard model.setTargetHeight(m.height, for: m.id, width: m.width, generation: m.generation) else { continue }
            if measuredWhileOpening(m.id, height: m.height) {
                // Its run draws it.
            } else if hadMeasurement {
                animateHeight(of: m.id, from: before, to: m.height)
            } else {
                hosts[m.id]?.state.containerHeight = inputs.animate ? m.height : nil
            }
            notePinMeasurement(m.id)
        }
    }

    /// Gives a row's run its real height, if it is opening in one.
    private func measuredWhileOpening(_ id: String, height: CGFloat) -> Bool {
        guard let key = foldOfRow[id], folds[key]?.isOpening == true else { return false }
        folds[key]?.measured(height, for: id)
        applyFold(key, at: CACurrentMediaTime())
        return true
    }

    private func animateHeight(of id: String, from: CGFloat, to: CGFloat) {
        guard from != to else { return }
        let eases = animator.eases[id] != nil || ChatListMotion.easesHeightChange(from: from, to: to)
        // An image group's images travel with its height.
        let movesImages = if case .piece(let piece)? = items[id], case .imageGroup = piece.content { true } else { false }
        if eases, !(movesImages && reducesMotion), inputs.animate, model.viewportHeight > 0, documentView.window != nil {
            let live: Bool = if case let .piece(piece)? = items[id] { piece.isLive } else { false }
            #if DEBUG
            SwitchLatencyProbe.note("heightEase")
            #endif
            animator.ease(id, from: from, to: to, duration: live ? 0.12 : 0.2)
        } else {
            animator.cancelEase(id)
            finishArrival(id)
            model.setDisplayHeight(to, for: id)
            hosts[id]?.state.containerHeight = inputs.animate ? to : nil
        }
    }

    /// Re-pins while the prompt and what follows it are still measuring for
    /// the first time, so only measurements can exhaust the slack, never an
    /// estimate. `land` ends the calibration.
    private func notePinMeasurement(_ id: String) {
        guard let pendingPin, let anchorIndex = model.index(of: pendingPin), let index = model.index(of: id),
              index >= anchorIndex else { return }
        model.setAnchor(pendingPin, inset: pinTopInset)
    }

    /// Realizes inside the window and frees only well outside it, so an item
    /// at the edge of a scroll is not built and torn down on every frame.
    private func realizeWindow(around offset: CGFloat) {
        #if DEBUG
        SwitchLatencyProbe.time("realizeWindow") { realizeWindowNow(around: offset) }
        #else
        realizeWindowNow(around: offset)
        #endif
    }

    private func realizeWindowNow(around offset: CGFloat) {
        let range = model.realizedRange(offset: offset)
        lastRealizedRange = range
        let kept = Set(model.realizedRange(offset: offset, overscan: model.overscan * 3).map { model.id(at: $0) })
        // Freeing a departure cancels the ease that would retire it, and it
        // would come back as a working indicator that never leaves. Freeing a
        // closing message's faded piece would likewise leave it half closed.
        for id in Array(hosts.keys) where !kept.contains(id) && departing[id] == nil && foldOfRow[id] == nil
            && closingRow?.foldedTail?.id != id { free(id) }
        for index in range {
            let id = model.id(at: index)
            guard hosts[id] == nil, !model.isWithheld(id), let item = items[id] else { continue }
            realize(id: id, item: item)
        }
    }

    private func realize(id: String, item: Item) {
        realizations += 1
        let state = ChatListItemState()
        let generation = model.realize(id)
        let view = dequeueHost()
        view.rootView = makeRoot(for: item, id: id, state: state, generation: generation)
        applyClipping(for: item, view: view, state: state)
        let host = Host(view: view, state: state, generation: generation, width: model.measurementWidth)
        hosts[id] = host
        let hadMeasurement = model.hasMeasurement(id)
        let before = model.displayHeight(of: id)
        #if DEBUG
        let measured = SwitchLatencyProbe.time("realizeMeasure") { naturalHeight(of: view) }
        #else
        let measured = naturalHeight(of: view)
        #endif
        model.setTargetHeight(measured, for: id, width: model.measurementWidth, generation: generation)
        if !hadMeasurement { notePinMeasurement(id) }
        if measuredWhileOpening(id, height: measured) {
            view.isHidden = false
            return
        }

        let arrives = inputs.arrivals.contains(id) && !consumedArrivals.contains(id)
        if arrives { consumedArrivals.insert(id) }
        if arrives, inputs.animate, model.viewportHeight > 0, documentView.window != nil {
            if case .piece(let piece) = item, arrivesInShownBubble(piece) { fadesInsideBubble.insert(id) }
            arriving.insert(id)
            model.setDisplayHeight(0, for: id)
            setOpacity(0, of: id, host)
            state.containerHeight = 0
            let delay = inputs.delayedArrivals.contains(id) ? ChatListMotion.indicatorHandoffDelay : 0
            animator.ease(id, from: 0, to: measured, duration: 0.2, delay: delay)
        } else if hadMeasurement, before != measured {
            // Realized again after its state was lost, at a different size.
            animateHeight(of: id, from: before, to: measured)
            state.containerHeight = inputs.animate ? model.displayHeight(of: id) : nil
        } else {
            state.containerHeight = inputs.animate ? measured : nil
        }
        view.isHidden = false
    }

    /// Lays out again every host measured at another width. During a live
    /// resize only the ones on screen do: the rest keep their old size until
    /// it ends, so each step of a drag pays only for the rows the reader sees.
    /// Returns whether any host was measured.
    @discardableResult
    private func remeasureStaleHosts(offset: CGFloat) -> Bool {
        let width = model.measurementWidth
        let stale = hosts.filter { id, host in host.width != width && departing[id] == nil }
        guard !stale.isEmpty else { return false }
        let onScreen: Set<String>? = isInLiveResize
            ? Set(model.realizedRange(offset: offset, overscan: 0).map { model.id(at: $0) })
            : nil
        var measured = false
        for (id, host) in stale where onScreen?.contains(id) ?? true {
            guard let item = items[id] else { continue }
            remeasure(id: id, item: item, host: host)
            measured = true
        }
        return measured
    }

    var isInLiveResize: Bool { liveResizeOverride ?? documentView.inLiveResize }
    /// Stands in for the window's live resize in a test.
    var liveResizeOverride: Bool?

    private func remeasure(id: String, item: Item, host: Host) {
        if let key = foldOfRow[id] { finishFold(key, at: .infinity) }
        // Measured at its natural height: with a container height still
        // applied, `fittingSize` would report the frame, not the content.
        host.state.containerHeight = nil
        host.view.rootView = makeRoot(for: item, id: id, state: host.state, generation: host.generation)
        applyClipping(for: item, view: host.view, state: host.state)
        hosts[id]?.width = model.measurementWidth
        let measured = naturalHeight(of: host.view)
        model.setTargetHeight(measured, for: id, width: model.measurementWidth, generation: host.generation)
        // A width change re-wraps everything at once; easing every row would
        // only smear the reflow.
        model.setDisplayHeight(measured, for: id)
        animator.cancelEase(id)
        finishArrival(id)
        host.state.containerHeight = inputs.animate ? measured : nil
    }

    /// Returns a host to the pool. An evicted item keeps its host while it
    /// holds the keyboard focus; a deleted one (`force`) gives it up.
    private func free(_ id: String, force: Bool = false) {
        #if DEBUG
        SwitchLatencyProbe.time("freeHost") { freeNow(id, force: force) }
        #else
        freeNow(id, force: force)
        #endif
    }

    private func freeNow(_ id: String, force: Bool) {
        guard let host = hosts[id] else { return }
        if let window = host.view.window, let responder = window.firstResponder as? NSView,
           responder.isDescendant(of: host.view) {
            guard force else { return }
            window.makeFirstResponder(nil)
        }
        hosts[id] = nil
        selection.release(id)
        finishArrival(id)
        fadesInsideBubble.remove(id)
        animator.cancelEase(id)
        // Dropped rather than kept: a pooled root that came back for the
        // same id would keep its `@State`, and it holds its own graph.
        host.view.rootView = AnyView(EmptyView())
        host.view.isHidden = true
        // A departure frees its host faded out; the next piece to dequeue it
        // would draw nothing yet still take clicks and selection.
        host.view.alphaValue = 1
        if pool.count < Self.poolLimit {
            pool.append(host.view)
        } else {
            host.view.removeFromSuperview()
        }
    }

    /// `fittingSize` only answers while intrinsic sizing is on, and leaving
    /// it on has every host's constraints re-evaluated on every pass.
    private func naturalHeight(of view: NSHostingView<AnyView>) -> CGFloat {
        view.sizingOptions = .intrinsicContentSize
        defer { view.sizingOptions = [] }
        return view.fittingSize.height - 2 * ChatListItemState.overhang
    }

    /// Whether an indicator is leaving. Its space closes faster than it
    /// fades, so clipping would cut it off.
    private func isFadingOut(_ id: String) -> Bool {
        departing[id].map { !$0.isFold && $0.isCollapsing } ?? false
    }

    /// A washed piece stays clipped even while live, because its wash follows
    /// the eased height and the text would spill past it.
    private func applyClipping(for item: Item, view: NSHostingView<AnyView>, state: ChatListItemState) {
        let overflows = if case let .piece(piece) = item {
            piece.isLive && piece.wash == .none && foldOfRow[piece.id] == nil || isFadingOut(piece.id)
        } else {
            false
        }
        state.clipsContent = !overflows
        view.clipsToBounds = !overflows
    }

    private func dequeueHost() -> NSHostingView<AnyView> {
        if let view = pool.popLast() { return view }
        let view = NSHostingView(rootView: AnyView(EmptyView()))
        view.sizingOptions = []
        view.clipsToBounds = true
        view.translatesAutoresizingMaskIntoConstraints = true
        documentView.addSubview(view)
        return view
    }

    private func makeRoot(for item: Item, id: String, state: ChatListItemState, generation: Int) -> AnyView {
        #if DEBUG
        return SwitchLatencyProbe.time("makeRoot") { makeRootNow(for: item, id: id, state: state, generation: generation) }
        #else
        return makeRootNow(for: item, id: id, state: state, generation: generation)
        #endif
    }

    private func makeRootNow(for item: Item, id: String, state: ChatListItemState, generation: Int) -> AnyView {
        let width = model.measurementWidth
        let onMeasure: (CGFloat) -> Void = { [weak self] height in
            self?.report(id: id, height: height, width: width, generation: generation)
        }
        let environment = ChatListItemEnvironment(
            chatFontSize: inputs.chatFontSize,
            revealModel: revealModel,
            paneFocus: paneFocus,
            workStartedAt: inputs.workStartedAt,
            linkDirectory: inputs.linkDirectory,
            linkTabID: inputs.tabID ?? inputs.linkTabID,
            redoContext: redoContext,
            subagentOpener: subagentOpener,
            sessionDirectory: sessionDirectory,
            proposalBoard: proposalBoard,
            repliesSentToParent: repliesSentToParent,
            selectionSpan: selection.isSelectable(id)
                ? ChatSelectionSpan(store: selection, pieceID: id, piece: selection.box(for: id))
                : nil
        )
        switch item {
        case .leadingInset:
            let height = inputs.leadingInset
            return AnyView(ChatListItemRoot(state: state, width: width, environment: environment) { state in
                Color.clear
                    .frame(height: height)
                    .containerHeight(state, onMeasure: onMeasure)
            }.id(id))
        case let .piece(piece):
            let onOpenPlan = onOpenPlan
            let showsWhole = departing[id]?.isFold == true
            let wipesFrom = handedOverCaptions[id]
            // Through the controller rather than captured, so a mounted row
            // calls whichever closure the list holds now.
            let onToggleAgentMessage: (String) -> Void = { [weak self] key in self?.onToggleAgentMessage(key) }
            let onToggleUserMessage: (String) -> Void = { [weak self] id in self?.onToggleUserMessage(id) }
            let onToggleTurn: (String) -> Void = { [weak self] key in self?.onToggleTurn(key) }
            return AnyView(ChatListItemRoot(state: state, width: width, environment: environment) { state in
                ChatPieceView(
                    piece: piece,
                    containerState: state,
                    onNaturalHeight: onMeasure,
                    onOpenPlan: onOpenPlan,
                    onToggleAgentMessage: onToggleAgentMessage,
                    onToggleUserMessage: onToggleUserMessage,
                    onToggleTurn: onToggleTurn,
                    showsWhole: showsWhole,
                    wipesFrom: wipesFrom
                )
                .listItemPadding(bleed: true, vertical: false)
            }.id(id))
        case .dock:
            let tabID = inputs.tabID ?? UUID()
            let onOpenPlan = onOpenPlan
            return AnyView(ChatListItemRoot(state: state, width: width, environment: environment) { state in
                PendingPermissionDock(tabID: tabID, onOpenPlan: onOpenPlan)
                    .listItemPadding(bleed: true)
                    .containerHeight(state, onMeasure: onMeasure)
            }.id(id))
        }
    }

    #if DEBUG
    /// Keeps the minimap's re-renders out of a scroll measurement.
    private static let skipsVisiblePublish = ProcessInfo.processInfo.environment["PLUME_NO_VISIBLE_PUBLISH"] == "1"
    #endif

    private func publishVisibleIDs(offset: CGFloat) {
        #if DEBUG
        guard !Self.skipsVisiblePublish else { return }
        SwitchLatencyProbe.time("publishVisible") { publishVisibleIDsNow(offset: offset) }
        #else
        publishVisibleIDsNow(offset: offset)
        #endif
    }

    private func publishVisibleIDsNow(offset: CGFloat) {
        let visible = Set(model.visibleIDs(offset: offset).filter { items[$0].map(isPiece) ?? false })
        guard visible != publishedVisibleIDs else { return }
        publishedVisibleIDs = visible
        let callback = onVisiblePieceIDs
        DispatchQueue.main.async { callback(visible) }
    }

    private func isPiece(_ item: Item) -> Bool {
        if case .piece = item { return true }
        return false
    }
}

/// The scroll view's document: flipped so y grows downward like the model,
/// and laid out by the controller.
final class ChatListDocumentView: NSView {
    weak var controller: ChatListController?

    override var isFlipped: Bool { true }

    private var pointerArea: NSTrackingArea?

    override func layout() {
        super.layout()
        controller?.layoutPass()
    }

    /// Rows a live resize left at their old width catch up.
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        controller?.updatePointer(at: event.locationInWindow)
    }

    override func mouseEntered(with event: NSEvent) {
        controller?.updatePointer(at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        controller?.pointerLeft()
    }

    /// A row's hosting view answers the cursor update when the pointer
    /// enters it, so the transcript sets its own cursor here as well.
    override func cursorUpdate(with event: NSEvent) {
        if controller?.updatePointer(at: event.locationInWindow) == .unowned {
            super.cursorUpdate(with: event)
        }
    }

    /// Only while a selection exists, collapsed at the start of a drag
    /// included, so a click in the gap between rows leaves the composer its
    /// keyboard.
    override var acceptsFirstResponder: Bool { controller?.selection.selection != nil }

    override func becomeFirstResponder() -> Bool {
        controller?.selection.setActive(window?.isKeyWindow ?? false)
        return true
    }

    override func resignFirstResponder() -> Bool {
        controller?.selection.setActive(false)
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyChanged), name: name, object: window)
        }
    }

    @objc private func keyChanged() {
        controller?.selection.setActive(window?.isKeyWindow == true && window?.firstResponder === self)
    }

    @objc func copy(_ sender: Any?) {
        controller?.copySelection(asPlainText: false)
    }

    @objc func copyAsPlainText(_ sender: Any?) {
        controller?.copySelection(asPlainText: true)
    }

    override func selectAll(_ sender: Any?) {
        controller?.selectAllText()
    }

    override func scrollPageUp(_ sender: Any?) {
        controller?.scrollPage(up: true)
    }

    override func scrollPageDown(_ sender: Any?) {
        controller?.scrollPage(up: false)
    }

}

extension ChatListDocumentView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)), #selector(copyAsPlainText(_:)): controller?.selection.hasSelection ?? false
        default: true
        }
    }

    func selectionMenu(file: ChatLinkOpener.LinkedFile? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Copy as Plain Text", action: #selector(copyAsPlainText(_:)), keyEquivalent: "").target = self
        if let file {
            menu.addItem(.separator())
            RowMenu.add(FileLinkMenu.entries(for: file), to: menu)
        }
        return menu
    }
}

// MARK: - Selection

extension ChatListController {
    func isInDocument(_ windowPoint: NSPoint) -> Bool {
        guard let hit = scrollView.window?.contentView?.hitTest(windowPoint) else { return false }
        return hit.isDescendant(of: documentView)
    }

    /// The position under a point only when it lands on a selectable `Text`.
    /// `character` picks the glyph under the point instead of the nearest
    /// boundary, for finding the word there.
    func selectionPosition(onTextAt windowPoint: NSPoint, character: Bool = false) -> ChatTextPosition? {
        guard let (id, host) = host(at: windowPoint), selection.isSelectable(id) else { return nil }
        let point = host.view.convert(windowPoint, from: nil)
        guard selection.layouts.isOnText(point, pieceID: id) else { return nil }
        return ChatTextPosition(
            pieceID: id,
            offset: selection.layouts.offset(at: point, pieceID: id, length: selection.length(of: id), character: character)
        )
    }

    /// Where a drag at this point puts the selection's focus. A point over a
    /// row with no selectable text lands on the nearest selectable boundary
    /// below it, or above it at the end of the transcript.
    func selectionPosition(nearest windowPoint: NSPoint, character: Bool = false) -> ChatTextPosition? {
        guard let (id, host) = host(at: windowPoint) else { return nil }
        if selection.isSelectable(id) {
            let point = host.view.convert(windowPoint, from: nil)
            return ChatTextPosition(
                pieceID: id,
                offset: selection.layouts.offset(at: point, pieceID: id, length: selection.length(of: id), character: character)
            )
        }
        let pieces = inputs.pieces
        guard let index = pieces.firstIndex(where: { $0.id == id }) else { return nil }
        if let next = pieces[index...].first(where: { selection.isSelectable($0.id) }) {
            return ChatTextPosition(pieceID: next.id, offset: 0)
        }
        return pieces[..<index].last { selection.isSelectable($0.id) }.map {
            ChatTextPosition(pieceID: $0.id, offset: selection.length(of: $0.id))
        }
    }

    /// Sets the cursor for the pointer at `windowPoint`: the I-beam over
    /// selectable text, the pointing hand over a link in it.
    @discardableResult
    func updatePointer(at windowPoint: NSPoint) -> ChatPointerKind {
        let kind = pointerKind(at: windowPoint)
        pointerCursor.move(to: kind)?.set()
        return kind
    }

    func pointerLeft() {
        pointerCursor.move(to: .unowned)?.set()
    }

    /// Content scrolls under a pointer that stays put.
    func updatePointerAfterScroll() {
        guard let window = documentView.window, window.isKeyWindow,
              NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
        else { return }
        let point = window.mouseLocationOutsideOfEventStream
        guard documentView.visibleRect.contains(documentView.convert(point, from: nil)) else { return }
        updatePointer(at: point)
    }

    func pointerKind(at windowPoint: NSPoint) -> ChatPointerKind {
        guard let hit = scrollView.window?.contentView?.hitTest(windowPoint), hit.isDescendant(of: documentView) else {
            return .unowned
        }
        if let position = selectionPosition(onTextAt: windowPoint, character: true) {
            return pointerSelectableText(of: position.pieceID)?.link(at: position.offset) == nil ? .text : .link
        }
        guard let row = hosts.first(where: { hit.isDescendant(of: $0.value.view) }) else { return .plain }
        return selection.isSelectable(row.key) ? .plain : .unowned
    }

    private func pointerSelectableText(of pieceID: String) -> ChatSelectableText? {
        if let pointerText, pointerText.id == pieceID { return pointerText.text }
        let text = selectableText(of: pieceID)
        pointerText = text.map { (pieceID, $0) }
        return text
    }

    /// The realized piece under a point, or the nearest one above or below
    /// it when the point falls between rows.
    private func host(at windowPoint: NSPoint) -> (String, Host)? {
        let point = documentView.convert(windowPoint, from: nil)
        let pieces = hosts.filter { id, host in
            guard !host.view.isHidden, let item = items[id] else { return false }
            return isPiece(item)
        }
        return pieces.min { lhs, rhs in
            verticalDistance(point.y, rowFrame(of: lhs.value)) < verticalDistance(point.y, rowFrame(of: rhs.value))
        }.map { ($0.key, $0.value) }
    }

    private func rowFrame(of host: Host) -> CGRect {
        host.view.frame.insetBy(dx: 0, dy: ChatListItemState.overhang)
    }

    private func verticalDistance(_ y: CGFloat, _ frame: CGRect) -> CGFloat {
        y < frame.minY ? frame.minY - y : (y > frame.maxY ? y - frame.maxY : 0)
    }

    func selectableText(of pieceID: String) -> ChatSelectableText? {
        inputs.pieces.first { $0.id == pieceID }.map(ChatSelectableText.init(piece:))
    }

    func takeSelectionFocus() {
        guard let window = documentView.window, window.firstResponder !== documentView else { return }
        window.makeFirstResponder(documentView)
    }

    /// Gives the keyboard back to this chat's composer when the selection
    /// that held it goes away. Called before a click is dispatched, never
    /// during a tracking loop (PLUME-106).
    ///
    /// Panes share one hosting view, so the composer is found by place: the
    /// visible one nearest below the transcript and overlapping it.
    func returnFocusToComposer() {
        guard documentView.window?.firstResponder === documentView else { return }
        focusComposer()
    }

    func focusComposer() {
        guard let window = documentView.window, let content = window.contentView else { return }
        let transcript = scrollView.convert(scrollView.bounds, to: nil)
        var composers: [ComposerNSTextView] = []
        Self.collectComposers(in: content, into: &composers)
        let candidates = composers.compactMap { composer -> (ComposerNSTextView, CGFloat)? in
            guard !composer.isHiddenOrHasHiddenAncestor else { return nil }
            let frame = composer.convert(composer.bounds, to: nil)
            guard frame.maxX > transcript.minX, frame.minX < transcript.maxX else { return nil }
            return (composer, abs(frame.maxY - transcript.minY))
        }
        guard let composer = candidates.min(by: { $0.1 < $1.1 })?.0 else { return }
        window.makeFirstResponder(composer)
    }

    private static func collectComposers(in view: NSView, into composers: inout [ComposerNSTextView]) {
        if let composer = view as? ComposerNSTextView { composers.append(composer) }
        for subview in view.subviews { collectComposers(in: subview, into: &composers) }
    }

    /// How far past the viewport's top or bottom edge a drag has gone; zero
    /// inside it.
    func autoscrollDelta(for windowPoint: NSPoint) -> CGFloat {
        let clip = scrollView.contentView
        let y = clip.convert(windowPoint, from: nil).y
        if y < clip.bounds.minY { return y - clip.bounds.minY }
        if y > clip.bounds.maxY { return y - clip.bounds.maxY }
        return 0
    }

    /// Scrolls the way a reader's wheel does, so the layout pass treats it
    /// as the reader's own scroll.
    func autoscroll(by delta: CGFloat) {
        guard delta != 0 else { return }
        let clip = scrollView.contentView
        let maxOffset = max(0, documentView.frame.height - clip.bounds.height)
        let step = max(-40, min(40, delta / 2))
        let offset = max(0, min(clip.bounds.origin.y + step, maxOffset))
        guard offset != clip.bounds.origin.y else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: offset))
        scrollView.reflectScrolledClipView(clip)
    }

    func selectAllText() {
        let pieces = inputs.pieces.filter { selection.isSelectable($0.id) }
        guard let first = pieces.first, let last = pieces.last else { return }
        selection.set(ChatSelection(
            anchor: ChatTextPosition(pieceID: first.id, offset: 0),
            focus: ChatTextPosition(pieceID: last.id, offset: selection.length(of: last.id))
        ))
        takeSelectionFocus()
    }

    /// Markdown as the string, with RTF beside it for editors that paste
    /// formatting; plain text alone on request.
    func copySelection(asPlainText: Bool) {
        guard let current = selection.selection, !current.isCollapsed else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if asPlainText {
            pasteboard.setString(ChatSelectionSerializer.plainText(of: inputs.pieces, selection: current), forType: .string)
            return
        }
        pasteboard.setString(ChatSelectionSerializer.markdown(of: inputs.pieces, selection: current), forType: .string)
        if let rtf = ChatSelectionSerializer.rtf(of: inputs.pieces, selection: current) {
            pasteboard.setData(rtf, forType: .rtf)
        }
    }
}

#if DEBUG
extension ChatListController {
    struct SelectableTextFrame {
        let pieceID: String
        let offset: Int
        let text: String
        /// AppKit window coordinates.
        let windowRect: CGRect
    }

    /// Every laid-out selectable `Text` of the realized, visible rows.
    func selectableTextFrames() -> [SelectableTextFrame] {
        var frames: [SelectableTextFrame] = []
        for (id, host) in hosts where !host.view.isHidden {
            for entry in selection.layouts.sortedEntries(of: id) where entry.layout != nil && !entry.frame.isEmpty {
                frames.append(SelectableTextFrame(
                    pieceID: id, offset: entry.offset, text: entry.text,
                    windowRect: host.view.convert(entry.frame, to: nil)
                ))
            }
        }
        return frames
    }

    /// The glyphs of `range`, a span of one `Text`'s own string, on the first
    /// line the range reaches.
    func windowRect(ofCharacters range: Range<Int>, pieceID: String, offset: Int) -> CGRect? {
        guard let host = hosts[pieceID], let entry = selection.layouts.entries[pieceID]?[offset],
              let layout = entry.layout, let origin = ChatTextGeometry.origin(of: layout) else { return nil }
        let lineStarts = WordReveal.lineStarts(
            of: layout, from: origin, paragraphStarts: WordReveal.paragraphStarts(in: entry.text)
        )
        var line: CGRect?
        for (textLine, lineStart) in zip(layout, lineStarts) {
            var rect: CGRect?
            for run in textLine {
                for slice in run {
                    guard let index = slice.characterIndices.first else { continue }
                    let start = lineStart + origin.distance(to: index)
                    guard range.contains(start) else { continue }
                    let bounds = slice.typographicBounds.rect
                    rect = rect.map { $0.union(bounds) } ?? bounds
                }
            }
            if let rect { line = rect; break }
        }
        guard let line else { return nil }
        return host.view.convert(line.offsetBy(dx: entry.frame.minX, dy: entry.frame.minY), to: nil)
    }

    /// The first link in the realized rows, as its `Text` and the link's span
    /// within it.
    func firstLink() -> (pieceID: String, offset: Int, range: Range<Int>)? {
        for piece in inputs.pieces where hosts[piece.id] != nil {
            guard let text = selectableText(of: piece.id) else { continue }
            for entry in selection.layouts.sortedEntries(of: piece.id) {
                guard let fragment = text.fragments.first(where: { $0.start == entry.offset }) else { continue }
                var count = 0
                for run in fragment.source.runs {
                    let length = String(fragment.source[run.range].characters).utf16.count
                    if run.link != nil { return (piece.id, entry.offset, count..<(count + length)) }
                    count += length
                }
            }
        }
        return nil
    }

    /// Selects from the start of the `occurrence`-th match of `from` to the
    /// end of the first match of `to` after it, or of `from` itself when `to`
    /// is nil. Returns false when either is not in the transcript.
    @discardableResult
    func selectText(from: String, to: String?, occurrence: Int) -> Bool {
        let starts = matches(of: from)
        guard starts.indices.contains(occurrence) else { return false }
        let start = starts[occurrence].start
        var end = starts[occurrence].end
        if let to {
            let order = ChatPieceOrder(inputs.pieces.map(\.id))
            guard let later = matches(of: to).first(where: { follows($0.start, start, in: order) }) else {
                return false
            }
            end = later.end
        }
        selection.set(ChatSelection(anchor: start, focus: end))
        takeSelectionFocus()
        return true
    }

    private func follows(_ lhs: ChatTextPosition, _ rhs: ChatTextPosition, in order: ChatPieceOrder) -> Bool {
        guard let left = order.index(of: lhs.pieceID), let right = order.index(of: rhs.pieceID) else { return false }
        return left != right ? left > right : lhs.offset >= rhs.offset
    }

    private func matches(of needle: String) -> [(start: ChatTextPosition, end: ChatTextPosition)] {
        guard !needle.isEmpty else { return [] }
        var found: [(start: ChatTextPosition, end: ChatTextPosition)] = []
        for piece in inputs.pieces where selection.isSelectable(piece.id) {
            for fragment in ChatSelectableText(piece: piece).fragments {
                let text = String(fragment.source.characters) as NSString
                var from = 0
                while from < text.length {
                    let range = text.range(of: needle, range: NSRange(location: from, length: text.length - from))
                    guard range.location != NSNotFound else { break }
                    let offset = fragment.start + range.location
                    found.append((
                        ChatTextPosition(pieceID: piece.id, offset: offset),
                        ChatTextPosition(pieceID: piece.id, offset: offset + range.length)
                    ))
                    from = range.location + max(range.length, 1)
                }
            }
        }
        return found
    }
}
#endif

/// The SwiftUI root of one hosted item.
///
/// A fresh root has none of the list's environment, so this puts back what
/// every row reads: the theme, the chat font size, the reveal model and the
/// working clock. It also lifts the lazy stack's height ceilings, which this
/// list has no need of. It reads the item's state itself, so a height ease
/// re-renders only this root.
struct ChatListItemEnvironment {
    var chatFontSize: CGFloat
    var revealModel: ChatRevealModel?
    var paneFocus: PaneFocusState?
    var workStartedAt: Date?
    /// Resolves relative paths in a clicked link. A hosted root inherits no
    /// environment, so the link handler has to be rebuilt here rather than
    /// reaching the row from the chat's own.
    var linkDirectory: URL?
    var linkTabID: UUID?
    /// What a user message's redo and fork buttons act on. Nil where the tab
    /// has no live session to rewind.
    var redoContext: MessageRedoContext?
    var subagentOpener: ChatSubagentOpener?
    var sessionDirectory: ChatSessionDirectory?
    var proposalBoard: ChatProposalBoard?
    var repliesSentToParent: Set<String> = []
    /// Set only on a piece whose text joins the transcript's selection.
    var selectionSpan: ChatSelectionSpan?
    /// A transcript is the user's own conversation, so its media may load
    /// local files.
    var sourceTrust: MarkdownSourceTrust = .local
}

struct ChatListItemRoot<Content: View>: View {
    let state: ChatListItemState
    let width: CGFloat
    let environment: ChatListItemEnvironment
    @ViewBuilder let content: (ChatListItemState) -> Content

    var body: some View {
        content(state)
            .frame(width: width, alignment: .top)
            .padding(.vertical, ChatListItemState.overhang)
            .environment(\.chatFontSize, environment.chatFontSize)
            .environment(\.chatRevealModel, environment.revealModel)
            .environment(\.paneFocus, environment.paneFocus)
            .environment(\.workStartedAt, environment.workStartedAt)
            .environment(\.messageRedoContext, environment.redoContext)
            .environment(\.chatSubagentOpener, environment.subagentOpener)
            .environment(\.chatSessionDirectory, environment.sessionDirectory)
            .environment(\.chatProposalBoard, environment.proposalBoard)
            .environment(\.chatRepliesSentToParent, environment.repliesSentToParent)
            .environment(\.chatSelectionSpan, environment.selectionSpan)
            .environment(\.markdownSourceTrust, environment.sourceTrust)
            .environment(\.markdownIsInTranscript, true)
            .chatLinkHandling(directory: environment.linkDirectory, tabID: environment.linkTabID)
            .plumeTheme(bodySize: environment.chatFontSize)
            .coordinateSpace(.named(ChatSelectionGeometry.rowSpace))
    }
}
