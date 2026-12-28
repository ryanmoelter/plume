import AppKit
import SwiftUI

/// The box an autocomplete list sits in: above the message field, below it when
/// the composer opens downward, or under the sidebar's icon name field.
/// Purely chrome: the rows come from `row`, and matching, selection and key
/// handling live with the caller.
struct ComposerSuggestionPanel<Item: Identifiable, Row: View>: View, ThemedView {
    @Environment(\.theme) var theme

    let items: [Item]
    let selectedIndex: Int
    let onSelect: (Int) -> Void
    /// Nothing between it and the panel's top edge, so it owes that edge the
    /// same inset it gives the sides. With the queued-messages strip above,
    /// the row spacing sets the gap instead.
    var isTopOfPanel = true
    /// Set when the list opens below the field, where the panel's bottom edge
    /// is owed the same inset.
    var isBottomOfPanel = false
    /// A caption under the rows, set off by a divider.
    var footer: String?
    /// An indeterminate progress caption on the edge away from the composer.
    var status: String?
    var maxListHeight: CGFloat = 200
    /// Scrolls back to the top whenever this changes. Nil never does.
    var scrollResetKey: String?
    /// A row's side padding, or nil for the composer's. Captions keep that inset.
    var rowPadding: CGFloat?
    @ViewBuilder let row: (Int, Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isBottomOfPanel {
                statusCaption
            }
            if !items.isEmpty {
                list
            }
            if isBottomOfPanel {
                statusCaption
            }
            if let footer {
                Divider()
                caption(footer)
            }
        }
        .clipShape(shape)
        .background(washColor, in: shape)
        .overlay { shape.strokeBorder(.separator) }
        .padding(.horizontal, -ComposerPanelMetrics.suggestionTextInset(rowPadding: textPadding))
        .padding(.top, isTopOfPanel ? -textInset : 0)
        .padding(.bottom, isBottomOfPanel ? -textInset : 0)
    }

    @ViewBuilder private var statusCaption: some View {
        if let status {
            if isBottomOfPanel && !items.isEmpty {
                statusDivider
            }
            caption(status, showsProgress: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !isBottomOfPanel && !items.isEmpty {
                statusDivider
            }
        }
    }

    private var statusDivider: some View {
        // The list inset already supplies part of the gap on the result side.
        Divider()
            .padding(isBottomOfPanel ? .top : .bottom, verticalPadding - rowInset)
            .padding(isBottomOfPanel ? .bottom : .top, verticalPadding)
    }

    private func caption(_ text: String, showsProgress: Bool = false) -> some View {
        let spinnerWidth: CGFloat = 12
        return Text(text)
            .font(typography.caption.font)
            .emphasis(.subtle)
            .padding(.leading, showsProgress ? spinnerWidth + Spacing.xs : 0)
            .overlay(alignment: .leading) {
                if showsProgress {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                        .frame(width: spinnerWidth, height: spinnerWidth)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, textInset)
            .padding(.vertical, verticalPadding)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        rowChrome(item, at: index, isSelected: index == selectedIndex)
                            .id(index)
                            .onTapGesture { onSelect(index) }
                    }
                }
                .padding(rowInset)
                .id(Self.topID)
            }
            .onChange(of: selectedIndex, initial: true) { _, newValue in
                proxy.scrollTo(newValue)
            }
            .onChange(of: scrollResetKey) {
                proxy.scrollTo(Self.topID, anchor: .top)
            }
        }
        .frame(maxHeight: maxListHeight)
    }

    private static var topID: String { "top" }

    private var textInset: CGFloat {
        ComposerPanelMetrics.suggestionTextInset()
    }

    /// The box steps out past the composer by everything its text pays
    /// inside it, so a row reads down the same edge as the message being
    /// typed. Its corner then cuts concentric to the panel at that smaller
    /// inset rather than at the composer's.
    private var boxCornerRadius: CGFloat {
        ComposerPanelMetrics.concentricRadius(
            outer: dimensions.panelCornerRadius,
            inset: dimensions.composerFieldInset - textInset
        )
    }

    private var shape: ComposerSuggestionShape {
        ComposerSuggestionShape(
            radius: boxCornerRadius,
            outerEdge: isBottomOfPanel ? .bottom : isTopOfPanel ? .top : nil
        )
    }

    private var rowInset: CGFloat { ComposerPanelMetrics.suggestionRowInset }
    private var textPadding: CGFloat { rowPadding ?? ComposerPanelMetrics.suggestionRowPadding }
    private var verticalPadding: CGFloat { Spacing.rowEdge }

    private func rowChrome(_ item: Item, at index: Int, isSelected: Bool) -> some View {
        row(index, item)
            .padding(.horizontal, textPadding)
            .padding(.vertical, verticalPadding)
            .background(
                isSelected ? colors.selection.emphasized(.divider, in: colors) : .clear,
                in: .rect(
                    cornerRadius: ComposerPanelMetrics.concentricRadius(
                        outer: boxCornerRadius,
                        inset: rowInset
                    ),
                    style: .continuous
                )
            )
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onSelect(index) }
    }

    private var washColor: AnyShapeStyle {
        colors.background.map(AnyShapeStyle.init) ?? AnyShapeStyle(.regularMaterial)
    }
}

extension View {
    /// Has VoiceOver speak `text` whenever it changes, for a list whose
    /// selection moves while focus stays in a text field.
    func announcesSelection(_ text: String?) -> some View {
        onChange(of: text, initial: true) {
            guard let text, NSWorkspace.shared.isVoiceOverEnabled else { return }
            AccessibilityNotification.Announcement(text).post()
        }
    }
}

nonisolated struct ComposerSuggestionShape: InsettableShape {
    let radius: CGFloat
    let outerEdge: VerticalEdge?
    private var insetAmount: CGFloat = 0

    init(radius: CGFloat, outerEdge: VerticalEdge?) {
        self.radius = radius
        self.outerEdge = outerEdge
    }

    func path(in rect: CGRect) -> Path {
        guard let outerEdge, rect.height < 2 * radius else {
            return RoundedRectangle(cornerRadius: radius, style: .continuous)
                .inset(by: insetAmount)
                .path(in: rect)
        }

        // Keep the corners next to the glass when both radii cannot fit.
        let outerRadius = min(radius, rect.height)
        let innerRadius = rect.height - outerRadius
        let topRadius = outerEdge == .top ? outerRadius : innerRadius
        let bottomRadius = outerEdge == .bottom ? outerRadius : innerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
        .inset(by: insetAmount)
        .path(in: rect)
    }

    func inset(by amount: CGFloat) -> Self {
        var shape = self
        shape.insetAmount += amount
        return shape
    }
}
