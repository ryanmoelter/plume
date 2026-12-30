import SwiftUI

/// A message that has not reached the agent, as its chip shows it.
struct QueuedMessageItem: Identifiable {
    enum State: Equatable {
        case queued
        /// A note from another agent or from Plume, which waits in Plume.
        case waiting(WaitingAgentMessage.Timing)
        /// Sent into the running turn. Edit and remove withdraw it, which
        /// only works until the model reads it.
        case delivering
        case withdrawing
        /// The model read it before a withdrawal landed.
        case absorbed

        var symbol: String {
            switch self {
            case .waiting(.withNextMessage), .waiting(.withPlanFeedback): "envelope"
            case .queued, .waiting: "clock"
            case .delivering, .withdrawing, .absorbed: "arrow.up.circle"
            }
        }

        /// What the symbol says, for VoiceOver.
        var symbolLabel: String {
            switch self {
            case .queued: "Queued"
            case .waiting: "Waiting"
            case .delivering, .absorbed: "Sent"
            case .withdrawing: "Withdrawing"
            }
        }

        /// Shown under the text.
        var caption: String? {
            if case .waiting(let timing) = self { timing.caption } else { nil }
        }

        var help: String {
            switch self {
            case .queued: "Queued — not sent yet"
            case .waiting(.whenAgentIsFree): "Waiting for the agent — it starts a turn on its own"
            case .waiting(.whenChildSessionsAreFree): "Waiting for the agent and its child sessions — it starts a turn on its own"
            case .waiting(.withNextMessage), .waiting(.withPlanFeedback): "Waiting for you — it doesn't start a turn"
            case .delivering: "Sent — Claude reads it after its current step"
            case .withdrawing: "Withdrawing…"
            case .absorbed: "Too late to withdraw — Claude already has it"
            }
        }

        var controlValue: String {
            switch self {
            case .waiting(.withNextMessage): "held"
            case .waiting(.withPlanFeedback): "held for plan"
            case .queued, .waiting: "queued"
            case .delivering, .withdrawing, .absorbed: "sent"
            }
        }

        var allowsChanges: Bool { self != .withdrawing && self != .absorbed }
    }

    /// Whose words it shows, which decides its edge and its font.
    enum Voice {
        case user
        case agent
        /// Plume's own line, such as a quota alert or a session starting.
        case plume
    }

    /// How the debug control server finds the chip.
    struct Control {
        var id: String
        var label: String
        var value: String
    }

    let id: String
    let text: String
    /// Who sent it, on a line of its own. Nil for the user's own message.
    var sender: WaitingAgentMessage.Sender?
    var voice = Voice.user
    /// Drawn instead of the state's.
    var icon: Icon?
    var imageCount = 0
    let state: State
    let control: Control
    var removeHelp = "Remove from queue"
    var onSendNow: (() -> Void)?
    /// Nil for a message Plume wrote, which only the user's own text can replace.
    var onEdit: (() -> Void)?
    /// Nil for a note the agent can't do without.
    let onRemove: (() -> Void)?
}

extension QueuedMessageItem {
    static let removeAndTellHelp = "Remove message and tell the sender"

    init(
        _ message: WaitingAgentMessage, awaitingPlanAnswer: Bool, removalTellsSender: Bool = false,
        onRemove: @escaping () -> Void
    ) {
        let state = State.waiting(message.timing(awaitingPlanAnswer: awaitingPlanAnswer))
        let (sender, voice, icon): (WaitingAgentMessage.Sender?, Voice, Icon?) = switch message.kind {
        case .message(let sender): (sender, .agent, nil)
        case .event(let kind, let sender): (sender, .plume, .init(event: kind, label: "Update"))
        case .quotaAlert: (nil, .plume, .init(event: .quotaAlert, label: "Quota alert"))
        }
        self.init(
            id: message.id.uuidString,
            text: message.text,
            sender: sender,
            voice: voice,
            icon: icon,
            state: state,
            control: .init(id: AccessibilityID.waitingAgentMessage, label: message.text, value: state.controlValue),
            removeHelp: message.kind == .quotaAlert ? "Remove alert" : removalTellsSender ? Self.removeAndTellHelp : "Remove message",
            onRemove: message.isRemovable ? onRemove : nil
        )
    }

    /// The symbol the chat gives the same line once it is sent.
    struct Icon {
        let symbol: String
        /// What it says, for VoiceOver.
        let label: String

        init(event: SideSessionEvent.Kind, label: String) {
            symbol = InjectedContent.sideSessionEvent(SideSessionEvent(kind: event, text: "")).markerSymbol
            self.label = label
        }
    }

    var symbol: String { icon?.symbol ?? state.symbol }

    var symbolLabel: String { icon?.label ?? state.symbolLabel }
}

/// The messages waiting above the composer. The user's own end at the
/// composer's trailing edge, and any other starts at the leading edge its
/// bubble takes in the chat. It scrolls within `maxHeight`, so they never
/// crowd out the chat.
///
/// It stays mounted while empty, or the last chip could not fade out. Its
/// height changes in one step even while the chips animate, because the chat
/// list eases each change of its bottom inset itself.
///
/// The scroll view is always `maxHeight` tall, past the top of the stack, and
/// the chips sit at its bottom. A scroll view that grew with them would carry
/// a chip that is only fading up from behind the composer.
struct QueuedMessageStack: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let items: [QueuedMessageItem]
    /// Nil before the chat has a height.
    let maxHeight: CGFloat?
    /// Room below the last chip, only while there is one.
    let bottomSpacing: CGFloat

    @State private var expandedIDs: Set<String> = []
    @State private var chipSizes: [String: CGSize] = [:]
    @State private var toggle: Toggle?
    /// The prompt the user queued last, until they scroll away from it.
    @State private var promptInViewID: String?
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtBottom = true

    var body: some View {
        Color.clear
            .frame(height: min(contentHeight, viewportHeight))
            .overlay(alignment: .bottom) { chips }
    }

    private var chips: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(items) { item in
                    QueuedMessageChip(item: item, isExpanded: expandedIDs.contains(item.id)) { hiddenHeight in
                        toggleChip(item.id, hiddenHeight: hiddenHeight)
                    }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { chipSizes[item.id] = $0 }
                    .frame(maxWidth: dimensions.composerPanelWidth, alignment: item.voice == .user ? .trailing : .leading)
                    .frame(maxWidth: .infinity, alignment: item.voice == .user ? .center : .leading)
                    .padding(.top, item.id == items.first?.id ? 0 : spacing)
                    .transition(.opacity)
                    .onDisappear {
                        chipSizes[item.id] = nil
                        expandedIDs.remove(item.id)
                    }
                }
            }
            .padding(.bottom, items.isEmpty ? 0 : bottomSpacing)
            .frame(maxWidth: .infinity, minHeight: viewportHeight, alignment: .bottom)
            .animation(animation, value: items.map(\.id))
            .coordinateSpace(.named(ScrollEdgeFade.contentSpace))
            // Masks the chips and not the scroll view, or the scroll bar
            // would fade too.
            .mask { ScrollEdgeMask() }
            .background { ShrinkingViewportPin(isEnabled: chipInViewID == nil) }
        }
        .scrollPosition($position)
        // The last chip stays in view until the user scrolls away from it. A
        // chip that is opening, or a prompt the user just queued, which goes
        // above the agents' messages, stays in view instead.
        .defaultScrollAnchor(isAtBottom && chipInViewID == nil ? .bottom : .top)
        .onScrollGeometryChange(for: ScrollState.self) { ScrollState($0) } action: { old, new in
            keepPlace(from: old, to: new)
        }
        .onScrollPhaseChange { _, phase in
            if phase == .tracking || phase == .interacting { promptInViewID = nil }
        }
        .onChange(of: items.filter { $0.voice == .user }.map(\.id)) { old, new in
            keepNewPromptInView(from: old, to: new)
        }
        .onChange(of: chipInViewOffset) { scrollToChipInView() }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(isOverflowing ? .automatic : .never)
        .scrollIndicatorsFlash(trigger: isOverflowing)
        .scrollClipDisabled(!isOverflowing)
        .frame(height: viewportHeight)
        // The chat keeps its clicks and scrolling beside and above the chips.
        .modifier(ChipHitArea(area: ChipArea(
            rows: items.compactMap { item in
                chipSizes[item.id].map { .init(size: $0, isTrailing: item.voice == .user) }
            },
            spacing: spacing,
            bottomInset: bottomSpacing,
            trailingColumnWidth: dimensions.composerPanelWidth
        )))
        .allowsHitTesting(!items.isEmpty)
    }

    /// Half of the chat that shows above the composer.
    static func maxHeight(inChatOfHeight height: CGFloat, composerHeight: CGFloat) -> CGFloat? {
        height > 0 ? max(80, ((height - composerHeight) / 2).rounded(.down)) : nil
    }

    private let spacing: CGFloat = Spacing.xs

    private var animation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.2) }

    private var viewportHeight: CGFloat { maxHeight ?? 0 }

    /// What the chips take once a chip that is opening or closing is done.
    private var contentHeight: CGFloat {
        let heights = items.compactMap { item in
            toggle?.chipID == item.id ? toggle?.restingHeight : chipSizes[item.id]?.height
        }
        guard !heights.isEmpty else { return 0 }
        return heights.reduce(bottomSpacing + spacing * CGFloat(heights.count - 1), +)
    }

    private func contentHeight(above chipID: String) -> CGFloat {
        items.prefix { $0.id != chipID }.reduce(0) { $0 + (chipSizes[$1.id]?.height ?? 0) + spacing }
    }

    private var isOverflowing: Bool { contentHeight > viewportHeight + 0.5 }

    // MARK: - Opening and closing a chip

    /// A chip on its way to showing more or less of its text.
    private struct Toggle: Equatable {
        let token = UUID()
        let chipID: String
        let restingHeight: CGFloat
    }

    private func toggleChip(_ id: String, hiddenHeight: CGFloat) {
        // A chip clicked again before it is done has a height between the two.
        let movingTo = toggle?.chipID == id ? toggle?.restingHeight : nil
        guard let height = movingTo ?? chipSizes[id]?.height else { return }
        let toggle = Toggle(
            chipID: id, restingHeight: height + (expandedIDs.contains(id) ? -hiddenHeight : hiddenHeight)
        )
        self.toggle = toggle
        if promptInViewID != id { promptInViewID = nil }
        withAnimation(animation) {
            expandedIDs.formSymmetricDifference([id])
        } completion: {
            if self.toggle == toggle { self.toggle = nil }
        }
    }

    // MARK: - Keeping a chip in view

    private var chipInViewID: String? { toggle?.chipID ?? promptInViewID }

    /// As near the top as the fade there and the chips below it allow, so an
    /// opened message reads from its start and a closed one stays in view.
    private var chipInViewOffset: CGFloat? {
        guard let id = chipInViewID, items.contains(where: { $0.id == id }) else { return nil }
        return max(0, contentHeight(above: id) - ScrollEdgeFade.height(inViewportOf: viewportHeight))
    }

    private func scrollToChipInView() {
        if let chipInViewOffset { position.scrollTo(y: chipInViewOffset) }
    }

    /// A prompt gets a new ID when it moves between the queue and the running
    /// turn, so only one more prompt than before is a new one.
    private func keepNewPromptInView(from old: [String], to new: [String]) {
        let added = new.filter { !old.contains($0) }
        let removed = old.filter { !new.contains($0) }
        let isPromptInViewGone = promptInViewID.map(removed.contains) ?? false
        if added.count > removed.count || isPromptInViewGone { promptInViewID = added.last }
    }

    /// Follows each step of a chip's opening or closing, and each change of
    /// the chips or the viewport.
    private func keepPlace(from old: ScrollState, to new: ScrollState) {
        isAtBottom = new.isAtBottom
        if !new.hasSizes(of: old) {
            scrollToChipInView()
        } else if toggle == nil, let chipInViewOffset {
            let place = min(chipInViewOffset, max(0, new.contentHeight - new.viewportSize.height))
            let wasInPlace = abs(old.offset - place) < 1
            if wasInPlace, abs(new.offset - place) >= 1 { promptInViewID = nil }
        }
    }

    private nonisolated struct ScrollState: Equatable {
        let offset: CGFloat
        let contentHeight: CGFloat
        let viewportSize: CGSize

        init(_ geometry: ScrollGeometry) {
            offset = geometry.contentOffset.y
            contentHeight = geometry.contentSize.height
            viewportSize = geometry.containerSize
        }

        var isAtBottom: Bool { offset + viewportSize.height >= contentHeight - 1 }

        func hasSizes(of other: Self) -> Bool {
            contentHeight == other.contentHeight && viewportSize == other.viewportSize
        }
    }

    /// Keeps the scroll position to itself: the stack updating on every step
    /// of a scroll would disturb the place it is keeping.
    private struct ChipHitArea: ViewModifier {
        var area: ChipArea
        @State private var hiddenBelow: CGFloat = 0

        func body(content: Content) -> some View {
            content
                .onScrollGeometryChange(for: CGFloat.self) {
                    max(0, $0.contentSize.height - $0.containerSize.height - $0.contentOffset.y)
                } action: { _, hidden in
                    hiddenBelow = hidden
                }
                .contentShape(scrolledArea)
        }

        private var scrolledArea: ChipArea {
            var area = area
            area.bottomInset -= hiddenBelow
            return area
        }
    }

    /// The chips and the gaps between them, and nothing beside them.
    private nonisolated struct ChipArea: Shape {
        struct Row {
            let size: CGSize
            let isTrailing: Bool
        }

        /// Top to bottom.
        let rows: [Row]
        let spacing: CGFloat
        /// From the bottom edge up to the last chip, negative when that chip
        /// is scrolled past the edge.
        var bottomInset: CGFloat
        /// The width of the centered column whose end the trailing chips take.
        let trailingColumnWidth: CGFloat

        func path(in rect: CGRect) -> Path {
            let trailingEdge = rect.maxX - max(0, rect.width - trailingColumnWidth) / 2
            var bottom = rect.maxY - bottomInset
            var path = Path()
            for (index, row) in rows.enumerated().reversed() {
                let height = row.size.height + (index == 0 ? 0 : spacing)
                let x = row.isTrailing ? trailingEdge - row.size.width : rect.minX
                let area = CGRect(x: x, y: bottom - height, width: row.size.width, height: height).intersection(rect)
                if !area.isNull { path.addRect(area) }
                bottom -= height
            }
            return path
        }
    }
}

/// Keeps the scroll view it is in at its bottom while the viewport shrinks.
///
/// SwiftUI moves the clip view to the new bottom before it makes the clip
/// view shorter, and AppKit limits that move to the bottom of the old height.
/// This moves it the rest of the way in the same layout pass.
private struct ShrinkingViewportPin: NSViewRepresentable {
    let isEnabled: Bool

    func makeNSView(context: Context) -> PinView { PinView() }

    func updateNSView(_ view: PinView, context: Context) { view.isEnabled = isEnabled }

    final class PinView: NSView {
        var isEnabled = true
        private weak var clipView: NSClipView?
        private var viewportHeight: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let clipView = enclosingScrollView?.contentView, clipView !== self.clipView else { return }
            if let old = self.clipView {
                NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: old)
            }
            self.clipView = clipView
            viewportHeight = clipView.frame.height
            clipView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(viewportDidChange), name: NSView.frameDidChangeNotification, object: clipView
            )
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func viewportDidChange() {
            guard let clipView, let document = clipView.documentView else { return }
            let old = viewportHeight
            viewportHeight = clipView.frame.height
            let wasAtBottom = clipView.bounds.minY >= document.frame.height - old - 1
            guard isEnabled, viewportHeight < old, wasAtBottom else { return }
            clipView.scroll(to: CGPoint(x: clipView.bounds.minX, y: max(0, document.frame.height - viewportHeight)))
            clipView.enclosingScrollView?.reflectScrolledClipView(clipView)
        }
    }
}

/// How far the chips fade at each edge of their viewport. An edge fades only
/// by what it hides, so a fade grows from nothing as the user scrolls away.
nonisolated struct ScrollEdgeFade: Equatable {
    static let contentSpace = "waiting-messages"

    let top: CGFloat
    let bottom: CGFloat

    init(hiddenAbove: CGFloat, hiddenBelow: CGFloat, viewportHeight: CGFloat) {
        let height = Self.height(inViewportOf: viewportHeight)
        top = min(max(0, hiddenAbove), height)
        bottom = min(max(0, hiddenBelow), height)
    }

    /// The edges that fade, for the debug control server.
    var controlValue: String {
        switch (top > 0, bottom > 0) {
        case (false, false): "none"
        case (true, false): "top"
        case (false, true): "bottom"
        case (true, true): "top and bottom"
        }
    }

    static func height(inViewportOf viewportHeight: CGFloat) -> CGFloat { min(24, viewportHeight / 4) }
}

/// Fades the content of the scroll view it is in at the edges of the viewport.
private struct ScrollEdgeMask: View {
    /// Room for the shadows the chips cast past the content.
    private let overhang: CGFloat = 40

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.bounds(of: .scrollView) ?? CGRect(origin: .zero, size: proxy.size)
            let fade = ScrollEdgeFade(
                hiddenAbove: viewport.minY, hiddenBelow: proxy.size.height - viewport.maxY,
                viewportHeight: viewport.height
            )
            VStack(spacing: 0) {
                Color.black.frame(height: overhang)
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: fade.top)
                Color.black
                    .plumeID(AccessibilityID.waitingMessagesFade, value: fade.controlValue)
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: fade.bottom)
                Color.black.frame(height: overhang)
            }
            .frame(width: viewport.width + 2 * overhang, height: viewport.height + 2 * overhang)
            .offset(x: viewport.minX - overhang, y: viewport.minY - overhang)
        }
    }
}

/// Fades a chip's text out in the lower half of the top fade, before its
/// glass, where the chat's text shows through.
private struct ChipTextFade: View {
    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.bounds(of: .scrollView) ?? CGRect(origin: .zero, size: proxy.size)
            let fade = ScrollEdgeFade(
                hiddenAbove: viewport.minY + proxy.frame(in: .named(ScrollEdgeFade.contentSpace)).minY, hiddenBelow: 0,
                viewportHeight: viewport.height
            )
            let start = viewport.minY + fade.top / 2
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: fade.top / 2)
                Color.black
            }
            .frame(height: proxy.size.height + max(0, -start))
            .offset(y: start)
        }
    }
}

/// One queued message, styled like the bubble it's about to become. Its
/// buttons are always visible rather than hover-revealed: reserving their
/// width while they're invisible most of the time reads as a layout bug.
///
/// Text past four lines fades out, and a click shows the rest.
private struct QueuedMessageChip: View, ThemedView {
    @Environment(\.theme) var theme

    let item: QueuedMessageItem
    let isExpanded: Bool
    /// Passed the height of the text past the fourth line.
    let onToggle: (CGFloat) -> Void

    @State private var shortTextHeight: CGFloat = 0
    @State private var fullTextHeight: CGFloat = 0

    var body: some View {
        // `.firstTextBaseline` rather than `.top`: the clock glyph and the
        // edit/remove icons are a different font size than the message text,
        // so top-aligning their frames left the clock sitting visibly above
        // the text's first line. Baseline alignment tracks that first line
        // instead, which also reads right once the text wraps to several.
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            message
            if item.state.allowsChanges {
                buttons
            } else if item.state == .withdrawing {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(Spacing.s)
        .mask { ChipTextFade() }
        .glassEffect(Glass.regular.tint(colors.surfaceTint), in: .rect(cornerRadius: CornerRadius.large))
        .plumeID(
            item.control.id, label: item.control.label, value: item.control.value,
            invoke: canToggle ? { toggle() } : nil
        )
    }

    /// Everything but the buttons, which keep their own tooltips and clicks.
    private var message: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            Image(systemName: item.symbol)
                .font(typography.caption.font)
                .foregroundStyle(supportingColor)
                .accessibilityLabel(item.symbolLabel)
            if !item.text.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xxxs) {
                    if let sender = item.sender {
                        senderLine(sender)
                    }
                    text
                    if let caption = item.state.caption {
                        Text(caption)
                            .font(typography.caption.font)
                            .foregroundStyle(supportingColor)
                    }
                }
            }
            if item.imageCount > 0 {
                Label(
                    item.imageCount == 1 ? "1 image" : "\(item.imageCount) images",
                    systemImage: "photo"
                )
                .font(typography.caption.font)
                .foregroundStyle(supportingColor)
            }
        }
        .contentShape(.rect)
        .onTapGesture { if canToggle { toggle() } }
        .pointerStyle(canToggle ? .link : nil)
        .help(canToggle ? "\(item.state.help)\n\(toggleHelp)" : item.state.help)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(canToggle ? .isButton : [])
        .accessibilityHint(canToggle ? toggleHelp : "")
        .accessibilityAction { if canToggle { toggle() } }
    }

    private func senderLine(_ sender: WaitingAgentMessage.Sender) -> some View {
        HStack(spacing: Spacing.xs) {
            Text("From \(sender.name)")
                .font(typography.caption.semibold)
                .lineLimit(1)
                .truncationMode(.middle)
            if let relation = sender.relation {
                Label {
                    Text(relation.title)
                } icon: {
                    Image(systemName: relation.symbol).imageScale(.small)
                }
                .labelStyle(.titleAndIcon)
                .font(typography.caption.font)
                .padding(.horizontal, Spacing.xs)
                .background(colors.surfaceTint, in: .capsule)
                .fixedSize()
            }
        }
        .foregroundStyle(supportingColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sender.accessibilityLabel)
    }

    /// One `Text` in both states: SwiftUI moves a truncated text's last words
    /// across the chip when its line limit animates.
    private var text: some View {
        OpeningText(openFraction: isExpanded ? 1 : 0) {
            styledText
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullTextHeight = $0 }
            styledText
                .lineLimit(4)
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shortTextHeight = $0 }
        }
        .mask {
            VStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: isTruncated && !isExpanded ? textStyle.lineHeight : 0)
            }
        }
    }

    private var styledText: some View {
        Text(item.voice == .agent ? agentText : AttributedString(item.text))
            .font(textStyle.font)
            .lineSpacing(textStyle.lineSpacing)
    }

    /// Emphasis and code as the chat draws them. A link is plain text here,
    /// where a click opens the chip.
    private var agentText: AttributedString {
        var text = MarkdownCache.inline(item.text)
        text.link = nil
        return text
    }

    /// The style the chat gives the same words.
    private var textStyle: Typography.Style {
        switch item.voice {
        case .user: typography.body
        case .agent: proseTypography.body
        case .plume: typography.caption
        }
    }

    private var isTruncated: Bool { fullTextHeight > shortTextHeight + 1 }

    private var canToggle: Bool { isExpanded || isTruncated }

    private func toggle() { onToggle(fullTextHeight - shortTextHeight) }

    private var toggleHelp: String { isExpanded ? "Click to show less" : "Click to show all of it" }

    /// Stronger than `.emphasis(.secondary)`, which is hard to read on the
    /// chip's tinted glass.
    private var supportingColor: Color { colors.surface(.secondary) }

    private var buttons: some View {
        HStack(spacing: Spacing.xs) {
            if let onSendNow = item.onSendNow {
                ChipButton(symbol: "arrow.up.circle.fill", help: sendNowHelp, label: "Send now", action: onSendNow)
                    .plumeID(AccessibilityID.queuedMessageSendNowButton, invoke: onSendNow)
            }
            if let onEdit = item.onEdit {
                ChipButton(symbol: "pencil.circle.fill", help: "Edit", label: "Edit message", action: onEdit)
                    .plumeID(AccessibilityID.queuedMessageEditButton, label: item.text, invoke: onEdit)
            }
            if let onRemove = item.onRemove {
                ChipButton(symbol: "xmark.circle.fill", help: item.removeHelp, label: item.removeHelp, action: onRemove)
                    .plumeID(AccessibilityID.queuedMessageRemoveButton, label: item.text, invoke: onRemove)
            }
        }
    }

    private var sendNowHelp: String {
        guard let chord = AppSettings.shared.shortcutBindings[.sendNow] else { return "Send now" }
        return "Send now (\(chord.displayName))"
    }
}

/// Shows its first subview as tall as its second, or more of it as it opens.
/// The fraction animates, so everything around the text is laid out again for
/// each frame and moves with the text's edge.
private struct OpeningText: Layout {
    var openFraction: CGFloat

    var animatableData: CGFloat {
        get { openFraction }
        set { openFraction = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let full = subviews[0].sizeThatFits(.init(width: proposal.width, height: nil))
        let short = min(full.height, subviews[1].sizeThatFits(.init(width: full.width, height: nil)).height)
        return CGSize(width: full.width, height: short + (full.height - short) * openFraction)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: .init(width: bounds.width, height: nil))
        }
    }

    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) -> CGFloat? {
        guard guide == .firstTextBaseline else { return nil }
        return bounds.minY + subviews[0].dimensions(in: .init(width: bounds.width, height: nil))[guide]
    }
}

private struct ChipButton: View, ThemedView {
    @Environment(\.theme) var theme

    let symbol: String
    let help: String
    let label: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(isHovered ? colors.foreground : colors.surface(.subtle))
                // Behind the symbol, so the larger target takes no room in the chip.
                .background {
                    Circle()
                        .fill(isHovered ? colors.surfaceTint : .clear)
                        .frame(width: Self.hitDiameter, height: Self.hitDiameter)
                        .contentShape(.circle)
                        .plumeHover { hovering in withAnimation(CopyGlyph.hoverAnimation) { isHovered = hovering } }
                }
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
    }

    private static let hitDiameter: CGFloat = 22
}
