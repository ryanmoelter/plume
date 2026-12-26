import SwiftUI

/// The images side by side in a foldable user message. They stay one piece
/// whether it is folded or open, so each image grows out of its thumbnail.
struct ChatImageGroup: Equatable {
    var images: [ChatImage]
    var isFolded: Bool
}

struct ChatImageGroupView: View {
    @State private var decoded = DecodedImages()

    let group: ChatImageGroup
    let pieceID: String
    let containerState: ChatListItemState?
    /// What the piece's height holds besides the images.
    let verticalInset: CGFloat
    let onShowAll: (() -> Void)?

    var body: some View {
        ChatImageGroupTiles(
            images: decoded.images(for: group.images),
            oversized: group.images.map(\.isOversized),
            isFolded: group.isFolded,
            pieceID: pieceID,
            containerState: containerState,
            verticalInset: verticalInset,
            onShowAll: onShowAll
        )
        .listItemPadding(vertical: false)
    }
}

/// A group can hold more images than `ChatImageCache` keeps, and would decode
/// them again on every redraw.
@MainActor
private final class DecodedImages {
    private var sources: [ChatImage] = []
    private var images: [NSImage?] = []

    func images(for sources: [ChatImage]) -> [NSImage?] {
        if sources != self.sources {
            images = sources.map { ChatImageCache.image(for: $0) }
            self.sources = sources
        }
        return images
    }
}

private struct ChatImageGroupTiles: View, ThemedView {
    @Environment(\.theme) var theme

    let images: [NSImage?]
    let oversized: [Bool]
    let isFolded: Bool
    let pieceID: String
    let containerState: ChatListItemState?
    let verticalInset: CGFloat
    let onShowAll: (() -> Void)?

    var body: some View {
        let sizes = images.map { $0?.size }
        SettledHeight(sizes: sizes, isFolded: isFolded) {
            GeometryReader { proxy in
                let frames = ChatImageGroupFrames(sizes: sizes, width: proxy.size.width)
                let openness = frames.openness(isFolded: isFolded, drawnHeight: containerState?.containerHeight.map { $0 - verticalInset })
                let growth = frames.growth(openness)
                ZStack(alignment: .topLeading) {
                    ForEach(images.indices, id: \.self) { index in
                        let isHidden = isFolded && index >= frames.thumbnailCount
                        tile(at: index, openness: openness, openWidth: frames.frame(at: index, openness: 1).width)
                            .opacity(index < frames.thumbnailCount ? 1 : growth)
                            .allowsHitTesting(!isHidden)
                            .accessibilityHidden(isHidden)
                            .plumeControlsHidden(isHidden)
                            .placed(in: frames.frame(at: index, openness: openness))
                    }
                    if frames.hiddenCount > 0, growth < 0.25 {
                        moreButton(count: frames.hiddenCount)
                            // Gone early, since the growing images pass under it.
                            .opacity(max(0, 1 - growth * 4))
                            .allowsHitTesting(isFolded)
                            .accessibilityHidden(!isFolded)
                            .plumeControlsHidden(!isFolded)
                            .placed(in: frames.moreFrame(openness: openness))
                    }
                }
            }
        }
    }

    private func tile(at index: Int, openness: CGFloat, openWidth: CGFloat) -> some View {
        ChatImageTile(
            image: images[index],
            missingReason: oversized[index] ? "Image too large to show" : "Image could not be decoded",
            position: "Image \(index + 1) of \(images.count)",
            controlLabel: "\(pieceID) \(index + 1)",
            openness: openness,
            openWidth: openWidth
        )
    }

    private func moreButton(count: Int) -> some View {
        Button { onShowAll?() } label: {
            Text("+\(count)")
                .font(typography.caption.font)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(colors.surfaceTint, in: .rect(cornerRadius: ChatImageTile.thumbnailRadius))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Show the whole message")
        .accessibilityLabel("Show \(count) more images")
        .plumeID(AccessibilityID.userMessageMoreImages, label: pieceID, value: "+\(count)", invoke: onShowAll)
        .disabled(onShowAll == nil)
    }
}

/// One image filling whatever frame it is given, cropped where the shapes
/// differ.
private struct ChatImageTile: View, ThemedView {
    static let thumbnailRadius: CGFloat = 6
    private static let openRadius: CGFloat = 8

    @Environment(\.theme) var theme

    let image: NSImage?
    let missingReason: String
    let position: String
    let controlLabel: String
    let openness: CGFloat
    let openWidth: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.thumbnailRadius + (Self.openRadius - Self.thumbnailRadius) * openness)
        if let image {
            Button { ChatImageView.open(image) } label: {
                Color.clear
                    .overlay { Image(nsImage: image).resizable().scaledToFill() }
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(colors.divider, lineWidth: 1) }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Open at full size")
            .accessibilityLabel(position)
            .plumeID(AccessibilityID.userMessageImage, label: controlLabel, invoke: { ChatImageView.open(image) })
        } else {
            Color.clear.overlay {
                ZStack {
                    Image(systemName: "photo.badge.exclamationmark").opacity(1 - openness)
                    Label(missingReason, systemImage: "photo.badge.exclamationmark")
                        .lineLimit(2)
                        .minimumScaleFactor(0.5)
                        .padding(.horizontal, 8)
                        .frame(width: openWidth, height: ChatImageGroupFrames.thumbnailSide)
                        .opacity(openness)
                }
                .font(typography.caption.font)
                .emphasis(.secondary)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(colors.divider, lineWidth: 1) }
            .help(missingReason)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(position). \(missingReason)")
        }
    }
}

private extension View {
    func placed(in frame: CGRect) -> some View {
        self.frame(width: frame.width, height: frame.height).offset(x: frame.minX, y: frame.minY)
    }
}

/// Reports the height the images settle at while they are still moving, or
/// the list would ease toward a moving target.
private nonisolated struct SettledHeight: Layout {
    var sizes: [CGSize?]
    var isFolded: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        let frames = ChatImageGroupFrames(sizes: sizes, width: width)
        return CGSize(width: width, height: isFolded ? frames.foldedHeight : frames.openHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: .init(bounds.size)) }
    }
}

/// Where each image sits, from a row of thumbnails to a column of images.
///
/// Between the two, the thumbnails step down into a staircase first and grow
/// only from there, so no two images overlap on the way. Images behind the
/// "+N" cell come out of its step.
nonisolated struct ChatImageGroupFrames {
    static let thumbnailSide: CGFloat = 52
    static let maxOpenHeight: CGFloat = 320
    /// Images past this many rows are counted in the last cell instead.
    static let maxThumbnailRows = 2
    private static let thumbnailSpacing: CGFloat = 6
    private static let openSpacing: CGFloat = 8
    private static let missingWidth: CGFloat = 220

    private let columns: Int
    /// The images that show folded. The rest are behind the "+N" cell.
    let thumbnailCount: Int
    let hiddenCount: Int
    let foldedHeight: CGFloat
    let openHeight: CGFloat
    private let stairs: [CGRect]
    private let moreStair: CGRect
    private let open: [CGRect]

    /// A nil size is an image that can't be shown.
    init(sizes: [CGSize?], width: CGFloat) {
        let step = Self.thumbnailSide + Self.thumbnailSpacing
        let columns = max(1, Int((width + Self.thumbnailSpacing) / step))
        self.columns = columns
        let capacity = columns * Self.maxThumbnailRows
        thumbnailCount = sizes.count > capacity ? capacity - 1 : sizes.count
        hiddenCount = sizes.count - thumbnailCount
        let rows = (min(sizes.count, capacity) + columns - 1) / columns
        foldedHeight = max(0, CGFloat(rows) * step - Self.thumbnailSpacing)

        var open: [CGRect] = []
        for size in sizes {
            var fitted = CGSize(width: min(width, Self.missingWidth), height: Self.thumbnailSide)
            if let size, size.width > 0, size.height > 0 {
                let scale = min(width / size.width, Self.maxOpenHeight / size.height)
                fitted = CGSize(width: size.width * scale, height: (size.height * scale).rounded(.up))
            }
            open.append(CGRect(origin: CGPoint(x: 0, y: open.last.map { $0.maxY + Self.openSpacing } ?? 0), size: fitted))
        }

        var stairs: [CGRect] = []
        func nextStair(height: CGFloat) -> CGRect {
            CGRect(
                x: CGFloat(stairs.count % columns) * step, y: stairs.last.map { $0.maxY + Self.openSpacing } ?? 0,
                width: Self.thumbnailSide, height: height
            )
        }
        for frame in open.prefix(thumbnailCount) {
            stairs.append(nextStair(height: min(Self.thumbnailSide, frame.height)))
        }
        let moreStair = nextStair(height: Self.thumbnailSide)
        self.moreStair = moreStair
        let slice = moreStair.height / CGFloat(max(hiddenCount, 1))
        for index in 0..<hiddenCount {
            stairs.append(CGRect(x: moreStair.minX, y: moreStair.minY + CGFloat(index) * slice, width: moreStair.width, height: slice))
        }
        self.stairs = stairs
        self.open = open
        openHeight = open.last?.maxY ?? 0
    }

    /// How far the list has opened the images, from the height it draws them
    /// at. 0 is folded and 1 is open. Images no taller open than folded just
    /// switch: a closing row would draw at the same heights as an arriving one.
    func openness(isFolded: Bool, drawnHeight: CGFloat?) -> CGFloat {
        guard let drawnHeight, openHeight - foldedHeight > 1 else { return isFolded ? 0 : 1 }
        return min(max((drawnHeight - foldedHeight) / (openHeight - foldedHeight), 0), 1)
    }

    /// The thumbnail cell at `index`, the last one for every image past it.
    func foldedFrame(at index: Int) -> CGRect {
        let cell = min(index, thumbnailCount)
        let step = Self.thumbnailSide + Self.thumbnailSpacing
        return CGRect(
            x: CGFloat(cell % columns) * step, y: CGFloat(cell / columns) * step,
            width: Self.thumbnailSide, height: Self.thumbnailSide
        )
    }

    func frame(at index: Int, openness: CGFloat) -> CGRect {
        guard openness > 0 else { return foldedFrame(at: index) }
        return openness < stairsOpenness
            ? Self.mix(foldedFrame(at: index), stairs[index], openness / stairsOpenness)
            : Self.mix(stairs[index], open[index], growth(openness))
    }

    func moreFrame(openness: CGFloat) -> CGRect {
        let folded = foldedFrame(at: thumbnailCount)
        return stairsOpenness > 0 ? Self.mix(folded, moreStair, min(openness / stairsOpenness, 1)) : folded
    }

    /// How far the images have grown since the staircase, from 0 to 1.
    func growth(_ openness: CGFloat) -> CGFloat {
        max(0, (openness - stairsOpenness) / (1 - stairsOpenness))
    }

    /// The openness at which the staircase fills the drawn height exactly, or
    /// earlier to leave wide, short images time to grow.
    private var stairsOpenness: CGFloat {
        guard openHeight - foldedHeight > 1, let stairsHeight = stairs.last?.maxY else { return 0 }
        return min(max((stairsHeight - foldedHeight) / (openHeight - foldedHeight), 0), 0.6)
    }

    private static func mix(_ from: CGRect, _ to: CGRect, _ progress: CGFloat) -> CGRect {
        func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * progress }
        return CGRect(
            x: mix(from.minX, to.minX), y: mix(from.minY, to.minY),
            width: mix(from.width, to.width), height: mix(from.height, to.height)
        )
    }
}
