import AppKit
import SwiftUI

/// What Edit ▸ Find acts on: the focused pane's chat tab.
struct ChatFindCommands {
    let open: () -> Void
    let next: () -> Void
    let previous: () -> Void
}

extension FocusedValues {
    @Entry var chatFindCommands: ChatFindCommands?
}

/// The find bar over the top of a chat, plus the Edit ▸ Find hooks the chat
/// publishes whether or not the bar is open.
struct ChatFindOverlay: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.paneFocus) private var paneFocus

    let model: ChatFindModel
    let commands: ChatListCommands
    let trailingReserve: CGFloat
    let topTrailingReserve: CGFloat
    var glass: Glass = .regular

    @State private var width: CGFloat = 0

    private nonisolated static let space = "plume.chat.find"
    /// Room left between the bar and a match scrolled up to it.
    private static let matchGap: CGFloat = Spacing.xs

    var body: some View {
        let isFocused = paneFocus?.isFocused ?? true
        ZStack(alignment: .top) {
            if model.isOpen, width > 0 {
                let placement = ChatFindBarPlacement(
                    width: width,
                    trailingReserve: trailingReserve,
                    topTrailingReserve: topTrailingReserve,
                    columnWidth: dimensions.contentWidth,
                    edgePadding: dimensions.horizontalEdgePadding,
                    gap: dimensions.panelInset
                )
                ChatFindBar(model: model, glass: glass)
                    .frame(width: placement.barWidth)
                    .padding(.leading, placement.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, dimensions.panelInset)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).maxY } action: { bottom in
                        model.obstructedTop = bottom + Self.matchGap
                    }
                    .transition(.opacity.combined(with: .offset(y: -8)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .coordinateSpace(.named(Self.space))
        .animation(.easeOut(duration: 0.15), value: model.isOpen)
        .focusedSceneValue(\.chatFindCommands, isFocused ? ChatFindCommands(
            open: { model.open() },
            next: { model.next() },
            previous: { model.previous() }
        ) : nil)
        .plumeMenuItem(AccessibilityID.chatFindOpenInvoke, isPresent: isFocused) { model.open() }
        .plumeMenuItem(AccessibilityID.chatFindNextInvoke, isPresent: isFocused) { model.next() }
        .plumeMenuItem(AccessibilityID.chatFindPreviousInvoke, isPresent: isFocused) { model.previous() }
        .onAppear { model.attach(commands) }
        .onDisappear { model.detach(commands) }
    }
}

/// Where the bar sits across a chat `width` wide: centered in the chat's
/// column, and shrunk, then pushed leading, to stay clear of the collapsed
/// side pane along the top.
struct ChatFindBarPlacement: Equatable {
    var leading: CGFloat
    var barWidth: CGFloat

    /// Room for the icon, the count, the three buttons and a usable field.
    static let minimumBarWidth: CGFloat = 300

    init(
        width: CGFloat,
        trailingReserve: CGFloat,
        topTrailingReserve: CGFloat,
        columnWidth: CGFloat,
        edgePadding: CGFloat,
        gap: CGFloat
    ) {
        let available = max(width - trailingReserve, 0)
        var barWidth = max(min(columnWidth, available - edgePadding * 2), 0)
        let center = available / 2
        var leading = center - barWidth / 2
        if topTrailingReserve > 0 {
            let limit = width - topTrailingReserve - gap
            if leading + barWidth > limit {
                barWidth = max(min(barWidth, (limit - center) * 2), min(Self.minimumBarWidth, barWidth))
                leading = max(min(center - barWidth / 2, limit - barWidth), edgePadding)
            }
        }
        self.leading = leading
        self.barWidth = barWidth
    }
}

private struct ChatFindBar: View, ThemedView {
    @Environment(\.theme) var theme

    let model: ChatFindModel
    let glass: Glass

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "magnifyingglass")
                .emphasis(.secondary)
            ChatFindField(model: model, query: model.query, focusRequest: model.focusRequest)
                .plumeID(
                    AccessibilityID.chatFindField,
                    value: model.query,
                    setValue: { model.setQuery($0) }
                )
            Text(model.countText)
                .monospacedDigit()
                .emphasis(.secondary)
                .lineLimit(1)
                .fixedSize()
                .plumeID(AccessibilityID.chatFindCount, value: model.countText)
            button("chevron.up", help: "Previous match (⇧⌘G)", id: AccessibilityID.chatFindPreviousButton) {
                model.previous()
            }
            .disabled(model.matchCount == 0)
            button("chevron.down", help: "Next match (⌘G)", id: AccessibilityID.chatFindNextButton) {
                model.next()
            }
            .disabled(model.matchCount == 0)
            button("xmark", help: "Close (Esc)", id: AccessibilityID.chatFindCloseButton) {
                model.close()
            }
        }
        .font(.callout)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .glassEffect(glass, in: .capsule)
        #if DEBUG
        .background {
            Color.clear.plumeID(AccessibilityID.chatFindCurrent, value: currentDescription)
        }
        #endif
    }

    private func button(_ symbol: String, help: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .imageScale(.small)
                .frame(width: 18, height: 18)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .emphasis(.secondary)
        .help(help)
        .accessibilityLabel(help)
        .plumeID(id, invoke: action)
    }

    #if DEBUG
    /// Which match is current, for a driver: `2 of 5: <piece id> 10..<14`.
    private var currentDescription: String {
        guard let index = model.currentIndex, let match = model.current else { return "none" }
        return "\(index + 1) of \(model.matchCount): \(match.pieceID) \(match.range.lowerBound)..<\(match.range.upperBound)"
    }
    #endif
}

/// An AppKit field, so Return, ⇧Return and Esc arrive as commands the bar
/// answers rather than as text, and focus is set without `FocusState`.
private struct ChatFindField: NSViewRepresentable {
    let model: ChatFindModel
    let query: String
    /// Read only so that a new request updates the field.
    let focusRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FindTextField(string: query)
        field.onMoveToWindow = { [weak coordinator = context.coordinator, weak field] in
            guard let coordinator, let field else { return }
            coordinator.focusIfRequested(field)
        }
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = .preferredFont(forTextStyle: .callout)
        field.placeholderString = "Find in chat"
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.model = model
        if field.stringValue != query { field.stringValue = query }
        context.coordinator.focusIfRequested(field)
    }

    final class FindTextField: NSTextField {
        var onMoveToWindow: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onMoveToWindow?() }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var model: ChatFindModel
        private var isFocusScheduled = false

        init(model: ChatFindModel) {
            self.model = model
        }

        /// The model, not this coordinator, records which request was
        /// served, so a field remounted by a task switch takes no focus.
        func focusIfRequested(_ field: NSTextField) {
            guard model.wantsFieldFocus, !isFocusScheduled else { return }
            isFocusScheduled = true
            // Out of SwiftUI's update pass before moving first responder.
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self else { return }
                isFocusScheduled = false
                guard model.wantsFieldFocus, let field, let window = field.window,
                      window.makeFirstResponder(field) else { return }
                field.currentEditor()?.selectAll(nil)
                model.fieldDidTakeFocus()
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.setQuery(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    model.previous()
                } else {
                    model.next()
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.complete(_:)):
                model.close()
                return true
            default:
                return false
            }
        }
    }
}
