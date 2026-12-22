import CoreGraphics
import Foundation

/// Where a changed image's sides go in its row. The document takes the row's
/// height from this and the cell its frames, so the two always agree.
nonisolated struct ReviewImageLayout: Equatable, Sendable {
    enum Role: String, Equatable, Sendable {
        case before
        case after
        case added
        case deleted
        case unchanged

        var title: String { rawValue.capitalized }
    }

    struct Slot: Equatable, Sendable {
        let role: Role
        let side: DiffImageSide
        let caption: CGRect
        /// The image, or the box around a note that stands in for it.
        let content: CGRect
    }

    static let maxImageHeight: CGFloat = 480
    /// Halves narrower than this stack instead.
    static let minHalfWidth: CGFloat = 240
    static let noteHeight: CGFloat = 72
    static let margin: CGFloat = 16
    static let gap: CGFloat = 16
    static let captionGap: CGFloat = 6
    private static let verticalPadding: CGFloat = 12

    let slots: [Slot]
    let height: CGFloat

    init(_ pair: DiffImagePair, width: CGFloat, captionHeight: CGFloat) {
        let sides: [(role: Role, side: DiffImageSide)] = switch (pair.before, pair.after) {
        case (let before?, let after?): [(.before, before), (.after, after)]
        case (let before?, nil): [(.deleted, before)]
        case (nil, let after?): [(pair.isUnchanged ? .unchanged : .added, after)]
        case (nil, nil): []
        }
        let available = max(width - 2 * Self.margin, 1)
        let half = floor((available - Self.gap) / 2)
        let isSideBySide = half >= Self.minHalfWidth
        let slotWidth = isSideBySide ? half : available
        let naturals = sides.map { $0.side.pixelSize.map(Self.naturalSize) }
        let scale = Self.scale(fitting: naturals.compactMap { $0 }, width: slotWidth)

        var slots: [Slot] = []
        var x = Self.margin
        var y = Self.verticalPadding
        var bottom = y
        for ((role, side), natural) in zip(sides, naturals) {
            let size = natural.map {
                CGSize(width: max(1, ($0.width * scale).rounded()), height: max(1, ($0.height * scale).rounded()))
            } ?? CGSize(width: slotWidth, height: Self.noteHeight)
            let content = CGRect(origin: CGPoint(x: x, y: y + captionHeight + Self.captionGap), size: size)
            slots.append(Slot(
                role: role, side: side,
                caption: CGRect(x: x, y: y, width: slotWidth, height: captionHeight),
                content: content
            ))
            bottom = max(bottom, content.maxY)
            if isSideBySide {
                x += slotWidth + Self.gap
            } else {
                y = content.maxY + Self.gap
            }
        }
        self.slots = slots
        height = ceil(bottom + Self.verticalPadding)
    }

    /// In points at 2x, as chats and file tabs size an image.
    static func naturalSize(_ pixels: CGSize) -> CGSize {
        CGSize(width: pixels.width / 2, height: pixels.height / 2)
    }

    /// One scale for every side, so a change in size shows as one.
    static func scale(fitting sizes: [CGSize], width: CGFloat) -> CGFloat {
        sizes.reduce(1) { min($0, width / $1.width, maxImageHeight / $1.height) }
    }
}

nonisolated extension DiffImageSide {
    /// Such as `1200 × 800 · 340 KB`.
    var detail: String {
        var parts: [String] = []
        if case .image(let width, let height, _) = content { parts.append("\(width) × \(height)") }
        if let byteCount { parts.append(byteCount.formatted(.byteCount(style: .file))) }
        return parts.joined(separator: " · ")
    }

    /// What stands in for the image, or nil when there is one.
    var note: String? {
        switch content {
        case .image: nil
        case .tooLarge: "Too large to show"
        case .lfsPointer: "Stored in Git LFS"
        case .unreadable: "Can't show this image"
        }
    }

    fileprivate var state: String {
        switch content {
        case .image(let width, let height, _): "\(width)x\(height)"
        case .tooLarge: "too-large"
        case .lfsPointer: "lfs-pointer"
        case .unreadable: "unreadable"
        }
    }
}

nonisolated extension DiffImagePair {
    /// For a driver to assert on: `before 1200x800, after 1200x900`.
    var summary: String {
        if isUnchanged, let after { return "unchanged \(after.state)" }
        return [before.map { "before \($0.state)" }, after.map { "after \($0.state)" }]
            .compactMap { $0 }.joined(separator: ", ")
    }
}
