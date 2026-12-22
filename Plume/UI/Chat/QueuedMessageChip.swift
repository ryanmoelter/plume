import SwiftUI

/// A message that has not reached the agent, as its chip shows it.
struct QueuedMessageItem: Identifiable {
    enum State: Equatable {
        case queued
        /// Another agent's message or a quota alert, which waits in Plume.
        case waiting(WaitingAgentMessage.Timing)
        /// Sent into the running turn. Edit and remove withdraw it, which
        /// only works until the model reads it.
        case delivering
        case withdrawing
        /// The model read it before a withdrawal landed.
        case absorbed

        var symbol: String {
            switch self {
            case .waiting(.withNextMessage), .waiting(.withPlanAnswer): "envelope"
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
            case .waiting(.whenAgentIsFree), .waiting(.withNextTurn): "Waiting for the agent — it starts a turn on its own"
            case .waiting(.withNextMessage), .waiting(.withPlanAnswer): "Waiting for you — it doesn't start a turn"
            case .delivering: "Sent — Claude reads it after its current step"
            case .withdrawing: "Withdrawing…"
            case .absorbed: "Too late to withdraw — Claude already has it"
            }
        }

        var controlValue: String {
            switch self {
            case .waiting(.withNextMessage): "held"
            case .waiting(.withPlanAnswer): "held for plan"
            case .queued, .waiting: "queued"
            case .delivering, .withdrawing, .absorbed: "sent"
            }
        }

        var allowsChanges: Bool { self != .withdrawing && self != .absorbed }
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
    var isQuotaAlert = false
    var imageCount = 0
    let state: State
    let control: Control
    var removeHelp = "Remove from queue"
    var onSendNow: (() -> Void)?
    /// Nil for a message Plume wrote, which only the user's own text can replace.
    var onEdit: (() -> Void)?
    let onRemove: () -> Void
}

extension QueuedMessageItem {
    init(_ message: WaitingAgentMessage, awaitingPlanAnswer: Bool, onRemove: @escaping () -> Void) {
        let state = State.waiting(message.timing(awaitingPlanAnswer: awaitingPlanAnswer))
        var sender: WaitingAgentMessage.Sender?
        if case .message(let from) = message.kind { sender = from }
        let isQuotaAlert = message.kind == .quotaAlert
        self.init(
            id: message.id.uuidString,
            text: message.text,
            sender: sender,
            isQuotaAlert: isQuotaAlert,
            state: state,
            control: .init(id: AccessibilityID.waitingAgentMessage, label: message.text, value: state.controlValue),
            removeHelp: isQuotaAlert ? "Remove alert" : "Remove message",
            onRemove: onRemove
        )
    }

    var symbol: String { isQuotaAlert ? Self.quotaAlertSymbol : state.symbol }

    var symbolLabel: String { isQuotaAlert ? "Quota alert" : state.symbolLabel }

    private static let quotaAlertSymbol =
        InjectedContent.sideSessionEvent(SideSessionEvent(kind: .quotaAlert, text: "")).markerSymbol
}

/// The messages waiting above the composer. It scrolls within `maxHeight`,
/// so they never crowd out the chat.
///
/// It stays mounted while empty, or the last chip could not fade out. Its
/// height changes in one step even while the chips animate, because the chat
/// list eases each change of its bottom inset itself.
struct QueuedMessageStack: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let items: [QueuedMessageItem]
    /// Nil before the chat has a height.
    let maxHeight: CGFloat?
    /// Room below the last chip, only while there is one.
    let bottomSpacing: CGFloat

    @State private var expandedIDs: Set<String> = []
    @State private var chipWidths: [String: CGFloat] = [:]
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                ForEach(items) { item in
                    QueuedMessageChip(item: item, isExpanded: expandedIDs.contains(item.id)) {
                        expandedIDs.formSymmetricDifference([item.id])
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { chipWidths[item.id] = $0 }
                    .frame(maxWidth: dimensions.contentWidth, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .transition(.opacity)
                    .onDisappear {
                        chipWidths[item.id] = nil
                        expandedIDs.remove(item.id)
                    }
                }
            }
            .padding(.bottom, items.isEmpty ? 0 : bottomSpacing)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        // The newest stays in view, except while the user reads a long one,
        // which must grow downward from where they clicked it.
        .defaultScrollAnchor(hasExpandedChip ? .top : .bottom)
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(isOverflowing ? .automatic : .never)
        .scrollIndicatorsFlash(trigger: isOverflowing)
        .scrollClipDisabled(!isOverflowing)
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        // The chat keeps its clicks and scrolling beside the chips.
        .contentShape(TrailingStrip(width: items.compactMap { chipWidths[$0.id] }.max() ?? 0))
        .animation(animation, value: items.map(\.id))
        .animation(animation, value: expandedIDs)
    }

    /// The share of the chat's height the chips may take. It leaves some
    /// chat above the composer at the smallest window height.
    static func maxHeight(inChatOfHeight height: CGFloat) -> CGFloat? {
        height > 0 ? max(80, height * 0.4) : nil
    }

    private var animation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.2) }

    private var isOverflowing: Bool { maxHeight.map { contentHeight > $0 + 0.5 } ?? false }

    private var hasExpandedChip: Bool { items.contains { expandedIDs.contains($0.id) } }

    private nonisolated struct TrailingStrip: Shape {
        let width: CGFloat

        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.maxX - width, y: rect.minY, width: width, height: rect.height))
        }
    }
}

/// One queued message, styled like the bubble it's about to become. Its
/// buttons are always visible rather than hover-revealed: reserving their
/// width while they're invisible most of the time reads as a layout bug.
///
/// Text past four lines is cut off, and a click shows the rest.
private struct QueuedMessageChip: View, ThemedView {
    @Environment(\.theme) var theme

    let item: QueuedMessageItem
    let isExpanded: Bool
    let onToggle: () -> Void

    @State private var shownTextHeight: CGFloat = 0
    @State private var fullTextHeight: CGFloat = 0

    var body: some View {
        // `.firstTextBaseline` rather than `.top`: the clock glyph and the
        // edit/remove icons are a different font size than the message text,
        // so top-aligning their frames left the clock sitting visibly above
        // the text's first line. Baseline alignment tracks that first line
        // instead, which also reads right once the text wraps to several.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            message
            if item.state.allowsChanges {
                buttons
            } else if item.state == .withdrawing {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(10)
        .glassEffect(Glass.regular.tint(colors.surfaceTint), in: .rect(cornerRadius: 10))
        .plumeID(
            item.control.id, label: item.control.label, value: item.control.value,
            invoke: canToggle ? onToggle : nil
        )
    }

    /// Everything but the buttons, which keep their own tooltips and clicks.
    private var message: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: item.symbol)
                .font(typography.caption.font)
                .foregroundStyle(supportingColor)
                .accessibilityLabel(item.symbolLabel)
            if !item.text.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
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
        .onTapGesture { if canToggle { onToggle() } }
        .pointerStyle(canToggle ? .link : nil)
        .help(canToggle ? "\(item.state.help)\n\(toggleHelp)" : item.state.help)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(canToggle ? .isButton : [])
        .accessibilityHint(canToggle ? toggleHelp : "")
        .accessibilityAction { if canToggle { onToggle() } }
    }

    private func senderLine(_ sender: WaitingAgentMessage.Sender) -> some View {
        HStack(spacing: 6) {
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
                .padding(.horizontal, 6)
                .background(colors.surfaceTint, in: .capsule)
                .fixedSize()
            }
        }
        .foregroundStyle(supportingColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(sender.accessibilityLabel)
    }

    private var text: some View {
        styledText
            .lineLimit(isExpanded ? nil : 4)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shownTextHeight = $0 }
            .background(alignment: .top) {
                if !isExpanded {
                    styledText
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullTextHeight = $0 }
                }
            }
    }

    private var styledText: some View {
        Text(item.text)
            .font(typography.body.font)
            .lineSpacing(typography.body.lineSpacing)
    }

    private var canToggle: Bool { isExpanded || fullTextHeight > shownTextHeight + 1 }

    private var toggleHelp: String { isExpanded ? "Click to show less" : "Click to show all of it" }

    /// Stronger than `.emphasis(.secondary)`, which is hard to read on the
    /// chip's tinted glass.
    private var supportingColor: Color { colors.surface(.secondary) }

    private var buttons: some View {
        HStack(spacing: 6) {
            if let onSendNow = item.onSendNow {
                ChipButton(symbol: "arrow.up.circle.fill", help: sendNowHelp, label: "Send now", action: onSendNow)
                    .plumeID(AccessibilityID.queuedMessageSendNowButton, invoke: onSendNow)
            }
            if let onEdit = item.onEdit {
                ChipButton(symbol: "pencil.circle.fill", help: "Edit", label: "Edit message", action: onEdit)
                    .plumeID(AccessibilityID.queuedMessageEditButton, label: item.text, invoke: onEdit)
            }
            ChipButton(symbol: "xmark.circle.fill", help: item.removeHelp, label: item.removeHelp, action: item.onRemove)
                .plumeID(AccessibilityID.queuedMessageRemoveButton, label: item.text, invoke: item.onRemove)
        }
    }

    private var sendNowHelp: String {
        guard let chord = AppSettings.shared.shortcutBindings[.sendNow] else { return "Send now" }
        return "Send now (\(chord.displayName))"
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
