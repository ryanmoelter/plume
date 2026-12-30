import SwiftUI

enum SwatchMetrics {
    static let regular: CGFloat = 22
    static let compact: CGFloat = 18
}

/// One round color swatch that selects something when clicked.
struct PaletteSwatch<Content: View>: View {
    let color: Color?
    let ringColor: Color
    let isSelected: Bool
    let help: String
    let plumeID: String
    let plumeLabel: String
    var size: CGFloat = SwatchMetrics.regular
    let select: () -> Void
    /// Drawn over the fill, as a "None" swatch's slash is.
    @ViewBuilder var overlay: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: select) {
            ZStack {
                if let color {
                    Circle().fill(color)
                } else {
                    Circle().strokeBorder(ringColor.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
                overlay()
                Circle()
                    .strokeBorder(ringColor, lineWidth: 2)
                    .padding(size < SwatchMetrics.regular ? -3 : -4)
                    .opacity(isSelected ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isSelected)
            }
            .frame(width: size, height: size)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .plumeID(
            plumeID,
            label: plumeLabel,
            value: isSelected ? "selected" : nil,
            invoke: select
        )
    }
}

extension PaletteSwatch where Content == EmptyView {
    init(
        color: Color?,
        ringColor: Color,
        isSelected: Bool,
        help: String,
        plumeID: String,
        plumeLabel: String,
        size: CGFloat = SwatchMetrics.regular,
        select: @escaping () -> Void
    ) {
        self.init(
            color: color,
            ringColor: ringColor,
            isSelected: isSelected,
            help: help,
            plumeID: plumeID,
            plumeLabel: plumeLabel,
            size: size,
            select: select,
            overlay: { EmptyView() }
        )
    }
}

/// A swatch with a caption beside it. The caption takes secondary emphasis
/// unless `captionColor` is given.
struct CaptionedSwatch<Swatch: View>: View {
    let caption: String
    var captionColor: Color?
    @ViewBuilder var swatch: () -> Swatch

    init(_ caption: String, captionColor: Color? = nil, @ViewBuilder swatch: @escaping () -> Swatch) {
        self.caption = caption
        self.captionColor = captionColor
        self.swatch = swatch
    }

    var body: some View {
        HStack(spacing: Spacing.xs) {
            swatch()
            if let captionColor {
                Text(caption).font(.caption).foregroundStyle(captionColor)
            } else {
                Text(caption).font(.caption).emphasis(.secondary)
            }
        }
    }
}
