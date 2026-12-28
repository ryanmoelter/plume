import SwiftUI

/// The sidebar's spacing. Row heights and header gaps are measured from the
/// macOS 26 `List(.sidebar)`; the selection fill takes the footer buttons'
/// horizontal bounds, so a selected task and a hovered footer row line up.
enum SidebarMetrics {
    /// From the column edge to a row's selection fill.
    static let listHorizontalInset: CGFloat = SidebarFooterMetrics.inset
    /// From the selection fill to the row's content.
    static let rowHorizontalPadding: CGFloat = Spacing.s
    /// Above and below a row's content, inside its fill.
    static let rowVerticalPadding: CGFloat = Spacing.rowEdge
    /// Above and below the Home and Reviews rows' content, inside their
    /// `rowVerticalPadding`.
    static let pinnedRowContentPadding: CGFloat = Spacing.xxxs
    /// Below the pinned rows, so the last one's content sits as far from the
    /// bar's edge as it does from the row above it.
    static let pinnedBarBottomPadding: CGFloat = rowVerticalPadding
    static let selectionCornerRadius: CGFloat = CornerRadius.medium
    /// From the selection fill's edge to a task's color bar.
    static let tintBarInset: CGFloat = 3
    static let tintBarWidth: CGFloat = 3
    /// A header sits 2 pt further out than a row's content, as the system's
    /// section headers do.
    static let headerLeadingPadding: CGFloat = 10
    /// The weight `sidebarSectionHeader()` gives a header's text.
    static let headerWeight = Font.Weight.semibold
    static let headerMinHeight: CGFloat = 19
    /// Wide enough at the task title's 13 pt for most popular symbols, so only
    /// a wide one pushes the title over.
    static let taskIconMinWidth: CGFloat = 20
    /// Wide enough at the header's 11 pt semibold for most popular symbols.
    static let headerIconMinWidth: CGFloat = 17
    /// Above every section header but the first.
    static let headerTopSpacing: CGFloat = 13
}

extension View {
    /// Lays this view out as a selectable sidebar row, with the selection
    /// fill behind it and, given a `tintBar` color, a bar at its leading edge.
    /// A `washTint` replaces the accent in the selection fill. A row with a
    /// `washID` hands its wash to the container's `sidebarSelectionWashHost`.
    func sidebarRow(isSelected: Bool, tintBar: Color? = nil, washTint: Color? = nil, washID: AnyHashable? = nil) -> some View {
        padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, SidebarMetrics.rowVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if let tintBar {
                    SidebarTintBar(color: tintBar)
                        .id(tintBar)
                        .transition(.opacity.animation(DragMotion.reveal))
                }
            }
            .modifier(SidebarSelectionBackground(isSelected: isSelected, tint: washTint, washID: washID))
            .contentShape(.rect)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// Styles this view as a sidebar section header: 11 pt semibold in the
    /// secondary text style.
    func sidebarSectionHeader() -> some View {
        font(.subheadline.weight(SidebarMetrics.headerWeight))
            .emphasis(.secondary)
            .padding(.leading, SidebarMetrics.headerLeadingPadding)
            .padding(.trailing, SidebarMetrics.rowHorizontalPadding)
            .frame(maxWidth: .infinity, minHeight: SidebarMetrics.headerMinHeight, alignment: .leading)
            .contentShape(.rect)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct SidebarSelectionBackground: ViewModifier {
    let isSelected: Bool
    let tint: Color?
    let washID: AnyHashable?

    func body(content: Content) -> some View {
        // One structure for both, so a row changing hands keeps its state.
        content
            .backgroundPreferenceValue(SidebarWashPreference.self) { source in
                if washID == nil {
                    SidebarSelectionFill(isSelected: isSelected, tint: tint, lines: source.lines)
                        .transition(.identity)
                }
            }
            .transformAnchorPreference(key: SidebarWashPreference.self, value: .bounds) { source, row in
                source = washID.flatMap { washID in
                    isSelected
                        ? SidebarWashSource(lines: source.lines, group: source.group, row: row, rowID: washID, tint: tint)
                        : nil
                } ?? SidebarWashSource()
            }
    }
}

/// The leading sliver of a rounded rect inset inside the selection fill, so
/// its ends curve concentrically with the fill's corners.
private struct SidebarTintBar: View {
    let color: Color

    var body: some View {
        let inset = SidebarMetrics.tintBarInset
        color
            .clipShape(.rect(cornerRadius: SidebarMetrics.selectionCornerRadius - inset))
            .padding(inset)
            .mask(alignment: .leading) {
                Rectangle().frame(width: inset + SidebarMetrics.tintBarWidth)
            }
            .accessibilityHidden(true)
    }
}

/// Gives every icon the same column, so labels line up whatever the symbol's
/// natural width.
struct SidebarIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: Spacing.xs) {
            configuration.icon
                .frame(width: 20)
            configuration.title
        }
    }
}

/// A leading icon or marker and a title. The icon sits in a column of at least
/// `iconMinWidth`, leading-aligned, and has no height of its own, so a tall
/// symbol draws past the title's line instead of changing the row's height.
struct SidebarIconTitle<Icon: View, Title: View>: View {
    let icon: Icon?
    let iconMinWidth: CGFloat
    let spacing: CGFloat
    @ViewBuilder let title: Title

    var body: some View {
        HStack(spacing: spacing) {
            if let icon {
                icon
                    .frame(minWidth: iconMinWidth, alignment: .leading)
                    .frame(height: 0)
            }
            title
        }
    }
}
