import AppKit
import SwiftUI
import Testing
@testable import Plume

/// The images of a foldable user message: thumbnails in at most two rows while
/// it is folded, and a column of full images once it opens.
@MainActor
struct ChatImageGroupTests {
    private typealias Frames = ChatImageGroupFrames

    private nonisolated static let tall = CGSize(width: 390, height: 844)
    private nonisolated static let wide = CGSize(width: 900, height: 200)
    /// Fits ten thumbnails across: ten of 52 points and nine gaps of 6.
    private static let tenColumns: CGFloat = 574

    // MARK: - Layout

    @Test func aFewImagesShareOneRowOfThumbnails() {
        for count in [1, 3, 10] {
            let frames = Frames(sizes: Array(repeating: Self.tall, count: count), width: Self.tenColumns)
            #expect(frames.thumbnailCount == count)
            #expect(frames.hiddenCount == 0)
            #expect(frames.foldedHeight == 52)
            #expect(frames.openHeight == CGFloat(count) * 320 + CGFloat(count - 1) * 8)
        }
    }

    @Test func thumbnailsStopAtTwoRowsAndCountTheRest() {
        let full = Frames(sizes: Array(repeating: Self.tall, count: 20), width: Self.tenColumns)
        #expect(full.thumbnailCount == 20)
        #expect(full.hiddenCount == 0)
        #expect(full.foldedHeight == 110)

        let over = Frames(sizes: Array(repeating: Self.tall, count: 21), width: Self.tenColumns)
        #expect(over.thumbnailCount == 19)
        #expect(over.hiddenCount == 2)
        #expect(over.foldedHeight == 110)
        #expect(over.foldedFrame(at: 19) == CGRect(x: 522, y: 58, width: 52, height: 52))
        #expect(over.foldedFrame(at: 20) == over.foldedFrame(at: 19))
    }

    @Test(arguments: [20, 52, 110, 168, 240, 400, 574, 900] as [CGFloat])
    func theCountIsRightAtEveryWidth(width: CGFloat) {
        for count in 1...30 {
            let frames = Frames(sizes: Array(repeating: Self.tall, count: count), width: width)
            #expect(frames.thumbnailCount + frames.hiddenCount == count)
            #expect(frames.hiddenCount != 1)
            #expect(frames.foldedHeight <= 110)
            let cells = (0..<count).map(frames.foldedFrame(at:))
            #expect(Set(cells.map { "\($0.origin)" }).count == frames.thumbnailCount + min(frames.hiddenCount, 1))
            #expect(cells.allSatisfy { $0.maxX <= max(width, 52) && $0.maxY <= frames.foldedHeight })
        }
    }

    /// The staircase between the two keeps every image clear of the others,
    /// and the last one ends where the row does.
    @Test(arguments: [2, 3, 9, 14, 24], [tall, wide])
    func imagesNeverOverlapOnTheWay(count: Int, size: CGSize) {
        let frames = Frames(sizes: Array(repeating: size, count: count), width: 400)
        for step in 0...100 {
            let openness = CGFloat(step) / 100
            let drawn = frames.foldedHeight + (frames.openHeight - frames.foldedHeight) * openness
            #expect(abs(frames.openness(isFolded: false, drawnHeight: drawn) - openness) < 0.001)
            // An image behind the "+N" cell shows only once it grows.
            let shown = frames.growth(openness) > 0 ? count : frames.thumbnailCount
            var placed = (0..<shown).map { frames.frame(at: $0, openness: openness) }
            if shown < count { placed.append(frames.moreFrame(openness: openness)) }
            for (index, frame) in placed.enumerated() {
                #expect(frame.maxY <= drawn + 0.5)
                #expect(placed[(index + 1)...].allSatisfy { $0.insetBy(dx: 0.01, dy: 0.01).intersection(frame).isEmpty })
            }
        }
    }

    @Test func imagesRestInTheirFoldedAndOpenFrames() {
        let frames = Frames(sizes: [Self.tall, Self.wide, nil], width: 400)
        #expect((0..<3).map { frames.frame(at: $0, openness: 0) } == (0..<3).map(frames.foldedFrame(at:)))
        let open = (0..<3).map { frames.frame(at: $0, openness: 1) }
        #expect(open[0].height == 320)
        #expect(open[1].width == 400)
        #expect(open[2].height == 52)
        #expect(open[2].maxY == frames.openHeight)
        #expect(frames.openness(isFolded: true, drawnHeight: nil) == 0)
        #expect(frames.openness(isFolded: false, drawnHeight: nil) == 1)
    }

    /// Nothing moves when both heights match, so the fold alone decides.
    @Test func anImageAsTallOpenAsFoldedFollowsTheFold() {
        let frames = Frames(sizes: [nil], width: 400)
        #expect(frames.foldedHeight == frames.openHeight)
        #expect(frames.openness(isFolded: true, drawnHeight: 52) == 0)
        #expect(frames.openness(isFolded: false, drawnHeight: 52) == 1)
        #expect(frames.frame(at: 0, openness: 0) == CGRect(x: 0, y: 0, width: 52, height: 52))
    }

    @Test func slimImagesAsTallOpenAsFoldedStillRestAsThumbnails() {
        let frames = Frames(sizes: Array(repeating: CGSize(width: 480, height: 12), count: 3), width: 480)
        #expect(frames.foldedHeight == frames.openHeight)
        #expect((0..<3).map { frames.frame(at: $0, openness: 0).minX } == [0, 58, 116])
        #expect((0..<3).allSatisfy { frames.frame(at: $0, openness: 0).size == CGSize(width: 52, height: 52) })
    }

    @Test(arguments: [2, 4])
    func wideShortImagesGrowGradually(count: Int) {
        let frames = Frames(sizes: Array(repeating: CGSize(width: 1400, height: 90), count: count), width: 480)
        let widths = stride(from: 0, through: 1, by: 0.05).map { frames.frame(at: 0, openness: $0).width }
        #expect(widths.first == 52)
        #expect(widths.last == 480)
        #expect(zip(widths, widths.dropFirst()).allSatisfy { $0 <= $1 && $1 - $0 < 100 })
    }

    @Test func aWideImageShorterOpenThanFoldedSwitches() {
        let frames = Frames(sizes: [CGSize(width: 1400, height: 90)], width: 480)
        #expect(frames.openHeight < frames.foldedHeight)
        for height in [10, 31, 40, 52] as [CGFloat] {
            #expect(frames.openness(isFolded: true, drawnHeight: height) == 0)
            #expect(frames.openness(isFolded: false, drawnHeight: height) == 1)
        }
    }

    // MARK: - Pieces

    private let undecodable = ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")
    private let dimensions = Dimensions(bodySize: 13)

    private func pieces(_ blocks: [ChatBlock], expanded: Bool = false) -> [ChatPiece] {
        ChatPieceSplitter.pieces(
            for: [ChatMessage(id: "u", role: .user, blocks: blocks, timestamp: nil)],
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedUserMessages: expanded ? ["u"] : [],
            dimensions: dimensions
        )
    }

    private func groups(_ pieces: [ChatPiece]) -> [(id: String, count: Int, isFolded: Bool)] {
        pieces.compactMap {
            guard case .imageGroup(let group) = $0.content else { return nil }
            return ($0.id, group.images.count, group.isFolded)
        }
    }

    private var longText: String { (1...20).map { "Line \($0)." }.joined(separator: "\n\n") }

    @Test(arguments: [false, true])
    func imagesTogetherAreOnePieceInBothStates(expanded: Bool) {
        let result = groups(pieces([.markdown(longText), .image(undecodable), .image(undecodable), .image(undecodable)], expanded: expanded))
        #expect(result.map(\.id) == ["u/1"])
        #expect(result.map(\.count) == [3])
        #expect(result.map(\.isFolded) == [!expanded])
    }

    @Test(arguments: [false, true])
    func imagesSeparatedByTextStayApart(expanded: Bool) {
        let blocks: [ChatBlock] = [.image(undecodable), .markdown(longText), .image(undecodable), .image(undecodable), .markdown("After."), .image(undecodable)]
        let result = groups(pieces(blocks, expanded: expanded))
        #expect(result.map(\.id) == ["u/0", "u/2", "u/5"])
        #expect(result.map(\.count) == [1, 2, 1])
    }

    @Test func aMessageTooShortToFoldKeepsItsImagesApart() {
        #expect(pieces([.markdown("Look."), .image(undecodable), .image(undecodable)]).map(\.kindName) == ["markdown.paragraph", "image", "image"])
    }

    // MARK: - The view

    private func height(_ images: [ChatImage], isFolded: Bool, width: CGFloat = 400, drawnHeight: CGFloat? = nil) -> CGFloat {
        let view = ChatImageGroupView(
            group: ChatImageGroup(images: images, isFolded: isFolded), pieceID: "u",
            containerState: ChatListItemState(containerHeight: drawnHeight), verticalInset: 0, onShowAll: nil
        )
        return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    /// The height it settles at, whatever the list draws it at meanwhile.
    @Test func theViewReportsItsSettledHeight() throws {
        let images = try Array(repeating: ChatImage.blank(Self.tall), count: 3)
        for drawnHeight in [nil, 52, 500, 976] as [CGFloat?] {
            #expect(height(images, isFolded: true, drawnHeight: drawnHeight) == 52)
            #expect(height(images, isFolded: false, drawnHeight: drawnHeight) == 976)
        }
    }

    @Test func anImageThatCannotBeShownKeepsAThumbnailsHeight() {
        #expect(height([undecodable], isFolded: true) == 52)
        #expect(height([undecodable], isFolded: false) == 52)
        #expect(height([undecodable, undecodable], isFolded: false) == 112)
    }

    @Test func aNarrowBubbleStillFoldsToTwoRows() throws {
        let images = Array(repeating: try ChatImage.blank(Self.tall), count: 12)
        #expect(height(images, isFolded: true, width: 200) == 110)
        #expect(height(images, isFolded: true, width: 30) == 110)
    }
}

extension ChatImage {
    static func blank(_ size: CGSize) throws -> ChatImage {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        return ChatImage(mediaType: "image/png", base64: png.base64EncodedString())
    }
}
