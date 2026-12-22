import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Plume

/// A flat PNG. `gray` changes its bytes without changing its size.
private func png(_ width: Int, _ height: Int, gray: CGFloat = 0.5, dpi: Double = 72) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

private let lfsPointer = Data("""
version https://git-lfs.github.com/spec/v1
oid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393
size 12345

""".utf8)

/// A scratch repository whose `main` holds the given files.
private struct Repository {
    let root: String

    init(_ files: [String: Data]) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "plume-image-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try git("init", "-b", "main")
        try git("config", "user.email", "test@example.com")
        try git("config", "user.name", "Test")
        try git("config", "commit.gpgsign", "false")
        for (name, data) in files { try write(data, to: name) }
        try git("add", ".")
        try git("commit", "--allow-empty", "-m", "init")
    }

    func git(_ arguments: String...) throws { try GitRunner.run(arguments, in: root) }

    func write(_ data: Data, to name: String) throws {
        try data.write(to: URL(fileURLWithPath: root).appending(path: name))
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    func content(_ path: String, range: DiffRange = .workingTree(baseRef: "main")) throws -> DiffFileContent {
        let resolved = try GitDiffEngine.resolve(range, in: root)
        let file = try #require(try GitDiffEngine.files(in: resolved).first { $0.path == path })
        return try GitDiffEngine.content(for: file, in: resolved)
    }

    func images(_ path: String, range: DiffRange = .workingTree(baseRef: "main")) throws -> DiffImagePair {
        guard case .images(let pair) = try content(path, range: range) else {
            Issue.record("expected images for \(path)")
            return DiffImagePair()
        }
        return pair
    }
}

/// How the engine loads a changed image from each kind of change.
struct DiffImageLoadingTests {
    @Test func aModifiedImageHasBothSides() throws {
        let repository = try Repository(["a.png": png(40, 20)])
        defer { repository.remove() }
        let changed = try png(60, 30)
        try repository.write(changed, to: "a.png")

        let pair = try repository.images("a.png")
        #expect(pair.summary == "before 40x20, after 60x30")
        #expect(pair.before?.image?.width == 40)
        #expect(pair.after?.byteCount == changed.count)
    }

    @Test func addedUntrackedAndDeletedImagesHaveOneSide() throws {
        let repository = try Repository(["gone.png": png(40, 20)])
        defer { repository.remove() }
        try repository.git("rm", "-q", "gone.png")
        try repository.write(png(10, 10), to: "staged.png")
        try repository.git("add", "staged.png")
        try repository.write(png(12, 12), to: "untracked.png")

        #expect(try repository.images("gone.png").summary == "before 40x20")
        #expect(try repository.images("staged.png").summary == "after 10x10")
        #expect(try repository.images("untracked.png").summary == "after 12x12")
    }

    @Test func anImageRemovedFromTheIndexButOnDiskHasBothSides() throws {
        let repository = try Repository(["a.png": png(40, 20)])
        defer { repository.remove() }
        try repository.git("rm", "-q", "--cached", "a.png")
        try repository.write(png(50, 20), to: "a.png")
        #expect(try repository.images("a.png").summary == "before 40x20, after 50x20")
    }

    @Test func aPureRenameShowsTheImageOnce() throws {
        let repository = try Repository(["old.png": png(40, 20)])
        defer { repository.remove() }
        try repository.git("mv", "old.png", "new.png")
        let pair = try repository.images("new.png")
        #expect(pair.isUnchanged)
        #expect(pair.before == nil)
        #expect(pair.summary == "unchanged 40x20")
    }

    @Test func aRenameWithChangesReadsTheOldPath() throws {
        let original = try png(40, 20)
        let repository = try Repository(["old.png": original])
        defer { repository.remove() }
        try repository.git("mv", "old.png", "new.png")
        // Bytes after a PNG's end keep it similar enough for git to pair.
        try repository.write(original + Data([1, 2, 3]), to: "new.png")
        try repository.git("add", ".")
        let pair = try repository.images("new.png")
        #expect(!pair.isUnchanged)
        #expect(pair.summary == "before 40x20, after 40x20")
    }

    @Test func aCommitRangeReadsTheNewSideFromItsHead() throws {
        let repository = try Repository(["a.png": png(40, 20)])
        defer { repository.remove() }
        try repository.write(png(60, 30), to: "a.png")
        try repository.git("commit", "-qam", "bigger")
        try repository.write(png(99, 99), to: "a.png")
        let pair = try repository.images("a.png", range: .commits(base: "HEAD~1", head: "HEAD"))
        #expect(pair.summary == "before 40x20, after 60x30")
    }

    @Test func aModeChangeIsNoChange() throws {
        let repository = try Repository(["a.png": png(40, 20)])
        defer { repository.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repository.root + "/a.png")
        #expect(try repository.content("a.png") == .empty)
    }

    @Test func aSideOverTheByteLimitKeepsOnlyItsSize() throws {
        let small = try png(4, 4)
        let repository = try Repository(["a.png": small])
        defer { repository.remove() }
        let large = small + Data(count: 5000)
        try repository.write(large, to: "a.png")
        let range = try GitDiffEngine.resolve(.workingTree(baseRef: "main"), in: repository.root)
        let file = try #require(try GitDiffEngine.files(in: range).first)

        guard case .images(let pair) = GitDiffEngine.imageContent(for: file, in: range, byteLimit: 4000) else {
            Issue.record("expected images")
            return
        }
        #expect(pair.summary == "before 4x4, after too-large")
        #expect(pair.after?.byteCount == large.count)

        try repository.git("commit", "-qam", "large")
        let committed = try GitDiffEngine.resolve(.commits(base: "HEAD~1", head: "HEAD"), in: repository.root)
        guard case .images(let blobs) = GitDiffEngine.imageContent(for: file, in: committed, byteLimit: 4000) else {
            Issue.record("expected images")
            return
        }
        #expect(blobs.summary == "before 4x4, after too-large")
    }

    @Test func anLFSPointerBesideAnImageGetsANote() throws {
        let repository = try Repository(["a.png": lfsPointer])
        defer { repository.remove() }
        try repository.write(png(40, 20), to: "a.png")
        let pair = try repository.images("a.png")
        #expect(pair.summary == "before lfs-pointer, after 40x20")
        #expect(pair.before?.byteCount == 12345)
    }

    @Test func aChangeBetweenLFSPointersStaysATextDiff() throws {
        let repository = try Repository(["a.png": lfsPointer])
        defer { repository.remove() }
        let changed = String(decoding: lfsPointer, as: UTF8.self).replacing("12345", with: "54321")
        try repository.write(Data(changed.utf8), to: "a.png")
        guard case .text = try repository.content("a.png") else {
            Issue.record("expected text")
            return
        }
    }

    @Test func aSymlinkIsNeverFollowed() throws {
        let repository = try Repository(["a.png": png(40, 20), "target.png": png(9, 9)])
        defer { repository.remove() }
        let link = repository.root + "/a.png"
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "target.png")
        #expect(try repository.images("a.png").summary == "before 40x20, after unreadable")
    }

    @Test func aBrokenSideKeepsTheOther() throws {
        let repository = try Repository(["a.png": png(40, 20)])
        defer { repository.remove() }
        try repository.write(Data([0, 1, 2, 3]), to: "a.png")
        #expect(try repository.images("a.png").summary == "before 40x20, after unreadable")
    }

    @Test func otherBinariesStayBinaryAndSVGStaysText() throws {
        let repository = try Repository(["a.bin": Data([0, 1]), "a.svg": Data("<svg/>\n".utf8), "fake.png": Data([0, 1])])
        defer { repository.remove() }
        try repository.write(Data([0, 2]), to: "a.bin")
        try repository.write(Data([0, 2]), to: "fake.png")
        try repository.write(Data("<svg></svg>\n".utf8), to: "a.svg")
        #expect(try repository.content("a.bin") == .binary)
        #expect(try repository.content("fake.png") == .binary)
        guard case .text = try repository.content("a.svg") else {
            Issue.record("expected text")
            return
        }
    }

    @Test func aLargeImageIsDownsampledButKeepsItsSize() throws {
        let side = DiffImageSide(decoding: try png(4800, 1000))
        #expect(side.pixelSize == CGSize(width: 4800, height: 1000))
        #expect(side.image?.width == 2400)
        #expect(side.image?.height == 500)
        #expect(side.withoutPixels.pixelSize == side.pixelSize)
        #expect(side.withoutPixels != side)
    }

    @Test func aFilesResolutionSetsItsNaturalSize() throws {
        let sides = try [72.0, 144, 300].map { DiffImageSide(decoding: try png(400, 200, dpi: $0)) }
        #expect(sides.map(\.naturalSize) == [
            CGSize(width: 400, height: 200), CGSize(width: 200, height: 100), CGSize(width: 200, height: 100),
        ])
        #expect(sides[1].withoutPixels.naturalSize == sides[1].naturalSize)
    }

    @Test func fileListsNameImages() {
        #expect(DiffFileSummary(path: "a.PNG", kind: .modified, isBinary: true).uncountedLabel == "image")
        #expect(DiffFileSummary(path: "a.zip", kind: .modified, isBinary: true).uncountedLabel == "bin")
        #expect(DiffFileSummary(path: "a.png", kind: .modified, addedLines: 1).uncountedLabel == nil)
    }
}

struct ReviewImageLayoutTests {
    private func side(_ width: Int, _ height: Int) -> DiffImageSide {
        DiffImageSide(content: .image(width: width, height: height, pixels: nil), byteCount: 340_000)
    }

    private func layout(_ pair: DiffImagePair, width: CGFloat = 1000) -> ReviewImageLayout {
        ReviewImageLayout(pair, width: width, captionHeight: 18)
    }

    @Test func bothSidesShareTheTighterScale() {
        let layout = layout(DiffImagePair(before: side(400, 200), after: side(1904, 952)))
        // Halves are (1000 - 32 - 16) / 2 = 476 pt; the after is 952 pt wide.
        #expect(layout.slots.map(\.content.size) == [CGSize(width: 100, height: 50), CGSize(width: 476, height: 238)])
        #expect(layout.slots.map(\.role) == [.before, .after])
        #expect(layout.slots[0].content.minY == layout.slots[1].content.minY)
        #expect(layout.height > layout.slots[1].content.maxY)
    }

    /// The after is the same picture redrawn for Retina.
    @Test func sidesOfTwoResolutionsShareOneScale() {
        var after = side(1904, 952)
        after.pointsPerPixel = 0.5
        let layout = layout(DiffImagePair(before: side(952, 476), after: after))
        #expect(layout.slots.map(\.content.size) == [CGSize(width: 476, height: 238), CGSize(width: 476, height: 238)])
    }

    @Test func anImageNeverGrowsAndNeverPassesTheHeightCap() {
        #expect(layout(DiffImagePair(after: side(40, 20))).slots[0].content.size == CGSize(width: 40, height: 20))
        let tall = layout(DiffImagePair(after: side(400, 4000))).slots[0].content
        #expect(tall.height == ReviewImageLayout.maxImageHeight)
        #expect(tall.width == 48)
    }

    @Test(arguments: [400, 527, 529, 1000])
    func aLoneSideTakesTheWholeWidth(width: CGFloat) {
        for pair in [DiffImagePair(after: side(1904, 200)), DiffImagePair(before: side(1904, 200)), DiffImagePair(after: side(1904, 200), isUnchanged: true)] {
            let slot = layout(pair, width: width).slots[0]
            #expect(slot.caption.width == width - 32)
            #expect(slot.content.width == width - 32)
        }
        let note = layout(DiffImagePair(after: DiffImageSide(content: .tooLarge)), width: width).slots[0]
        #expect(note.content.width == width - 32)
    }

    @Test @MainActor func aCaptionShortOfRoomDropsTheFileSizeFirst() {
        let appearance = ReviewDocumentControllerTests.appearance
        func length(_ side: DiffImageSide, width: CGFloat) -> Int {
            CTLineGetStringRange(ReviewImageCell.caption("Before", details: side.details, color: .red, width: width, appearance: appearance)).length
        }
        let large = side(30000, 30000)
        #expect(large.details == ["30000 × 30000 · 340 kB", "30000 × 30000"])
        #expect(length(large, width: 1000) == "Before  30000 × 30000 · 340 kB".count)
        #expect(length(large, width: ReviewImageLayout.minHalfWidth) >= "Before  30000 × 30000".count)
        let narrow = CGFloat("Before  30000 × 30000 ·".count) * ReviewDocumentMetrics(font: appearance.font).characterWidth
        #expect(length(large, width: narrow) == "Before  30000 × 30000".count)
    }

    @Test func narrowPanesStackTheBeforeOnTop() {
        let layout = layout(DiffImagePair(before: side(400, 200), after: side(400, 200)), width: 400)
        #expect(layout.slots[0].content.minX == layout.slots[1].content.minX)
        #expect(layout.slots[1].caption.minY > layout.slots[0].content.maxY)
        #expect(layout.height > layout.slots[1].content.maxY)
    }

    @Test func aSideWithoutAnImageGetsANote() {
        let layout = layout(DiffImagePair(before: DiffImageSide(content: .tooLarge, byteCount: 1), after: side(400, 200)))
        #expect(layout.slots[0].content.size == CGSize(width: 476, height: ReviewImageLayout.noteHeight))
        #expect(layout.slots[1].content.size == CGSize(width: 400, height: 200))
    }

    @Test func oneSidedChangesNameTheirRole() {
        #expect(layout(DiffImagePair(after: side(4, 4))).slots.map(\.role) == [.added])
        #expect(layout(DiffImagePair(before: side(4, 4))).slots.map(\.role) == [.deleted])
        #expect(layout(DiffImagePair(after: side(4, 4), isUnchanged: true)).slots.map(\.role) == [.unchanged])
    }

    @Test func extremeSizesStayPositive() {
        let slots = layout(DiffImagePair(before: side(1, 1), after: side(1, 100_000)), width: 0).slots
        #expect(slots.allSatisfy { $0.content.width >= 1 && $0.content.height >= 1 })
    }
}

/// An image in the document and in the model that feeds it.
@MainActor
struct ReviewImageDocumentTests {
    @Test func anImageIsTheOnlyRowUnderItsHeader() {
        let pair = DiffImagePair(after: DiffImageSide(content: .image(width: 40, height: 20, pixels: nil)))
        let segment = ReviewDocument.segment(
            file: DiffFileSummary(path: "a.png", kind: .added, isBinary: true),
            state: .loaded(ReviewDocument.body(for: .images(pair), path: "a.png"), version: 1),
            collapsed: false, comments: []
        )
        #expect(segment.rows.count == 2)
        #expect(segment.rows.last?.kind == .images(pair))
    }

    @Test func theRowFollowsTheDocumentsWidth() throws {
        let side = DiffImageSide(decoding: try png(1600, 800))
        let pair = DiffImagePair(before: side, after: side)
        let controller = ReviewDocumentController(appearance: ReviewDocumentControllerTests.appearance)
        let window = ReviewDocumentControllerTests.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        controller.setSegments([ReviewDocument.segment(
            file: DiffFileSummary(path: "a.png", kind: .modified, isBinary: true),
            state: .loaded(.images(pair), version: 1), collapsed: false, comments: []
        )])
        ReviewDocumentControllerTests.settle(window, controller)

        func expectRowToMatchItsLayout() throws {
            let layout = ReviewImageLayout(pair, width: controller.imageWidth, captionHeight: controller.metrics.lineHeight)
            #expect(controller.tableView.rect(ofRow: 1).height == layout.height)
            let cell = try #require(controller.tableView.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ReviewImageCell)
            cell.layoutSubtreeIfNeeded()
            let tiles = cell.subviews.compactMap { $0 as? ReviewImageTile }
            #expect(tiles.map(\.frame) == layout.slots.map(\.content))
            #expect(tiles.allSatisfy { $0.image != nil && !$0.isHidden })
        }
        try expectRowToMatchItsLayout()
        let wide = controller.tableView.rect(ofRow: 1).height

        window.setContentSize(NSSize(width: 420, height: 400))
        ReviewDocumentControllerTests.settle(window, controller)
        try expectRowToMatchItsLayout()
        #expect(controller.tableView.rect(ofRow: 1).height != wide)
    }

    private func side(_ width: Int, _ height: Int, hash: String? = nil) -> DiffImageSide {
        DiffImageSide(content: .image(width: width, height: height, pixels: nil), hash: hash)
    }

    /// The row keeps its cell, or a rewrite would have nothing to fade from.
    @Test func onlyARewrittenImageFades() throws {
        let controller = ReviewDocumentController(appearance: ReviewDocumentControllerTests.appearance)
        let window = ReviewDocumentControllerTests.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        func show(_ path: String, _ side: DiffImageSide, version: Int) throws -> ReviewImageCell {
            controller.setSegments([imageSegment(path, DiffImagePair(after: side), version: version)])
            let cell = try #require(controller.tableView.view(atColumn: 0, row: 1, makeIfNecessary: true) as? ReviewImageCell)
            return cell
        }
        func fades(_ cell: ReviewImageCell) -> Bool { cell.layer?.animation(forKey: kCATransition) != nil }

        let first = try show("a.png", side(40, 20, hash: "1"), version: 1)
        ReviewDocumentControllerTests.settle(window, controller)
        #expect(!fades(first))
        #expect(!fades(try show("a.png", DiffImageSide(content: .image(width: 40, height: 20, pixels: nil), hash: "1"), version: 2)))

        let rewritten = try show("a.png", side(40, 20, hash: "2"), version: 3)
        #expect(rewritten === first)
        #expect(fades(rewritten) != NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)

        rewritten.layer?.removeAllAnimations()
        #expect(!fades(try show("b.png", side(40, 20, hash: "3"), version: 1)))
    }

    private func imageSegment(_ path: String, _ pair: DiffImagePair, version: Int = 1) -> ReviewDocumentSegment {
        ReviewDocument.segment(
            file: DiffFileSummary(path: path, kind: .modified, isBinary: true),
            state: .loaded(.images(pair), version: version), collapsed: false, comments: []
        )
    }

    private func scroll(_ controller: ReviewDocumentController, to fraction: CGFloat, ofRow row: Int) {
        let rect = controller.tableView.rect(ofRow: row)
        let clip = controller.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: rect.minY + rect.height * fraction))
        controller.scrollView.reflectScrolledClipView(clip)
    }

    private func fraction(_ controller: ReviewDocumentController, ofRow row: Int) -> CGFloat {
        let rect = controller.tableView.rect(ofRow: row)
        return (controller.scrollView.contentView.bounds.minY - rect.minY) / rect.height
    }

    @Test func resizingPastTheStackingWidthKeepsThePlaceInTheImage() {
        let controller = ReviewDocumentController(appearance: ReviewDocumentControllerTests.appearance)
        let window = ReviewDocumentControllerTests.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        window.setContentSize(NSSize(width: 480, height: 300))
        let tall = DiffImagePair(before: side(400, 400), after: side(400, 400))
        controller.setSegments([imageSegment("a.png", tall), imageSegment("b.png", tall), imageSegment("c.png", tall)])
        ReviewDocumentControllerTests.settle(window, controller)
        let stacked = controller.tableView.rect(ofRow: 1).height
        scroll(controller, to: 0.9, ofRow: 1)

        window.setContentSize(NSSize(width: 600, height: 300))
        ReviewDocumentControllerTests.settle(window, controller)

        #expect(controller.tableView.rect(ofRow: 1).height < stacked / 2)
        #expect(abs(fraction(controller, ofRow: 1) - 0.9) < 0.01)

        window.setContentSize(NSSize(width: 480, height: 300))
        ReviewDocumentControllerTests.settle(window, controller)
        #expect(abs(fraction(controller, ofRow: 1) - 0.9) < 0.01)
    }

    @Test func aShorterImageKeepsThePlaceInItsRow() {
        let controller = ReviewDocumentController(appearance: ReviewDocumentControllerTests.appearance)
        let window = ReviewDocumentControllerTests.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        let below = imageSegment("b.png", DiffImagePair(after: side(400, 480))), last = imageSegment("c.png", DiffImagePair(after: side(400, 480)))
        controller.setSegments([imageSegment("a.png", DiffImagePair(after: side(400, 480))), below, last])
        ReviewDocumentControllerTests.settle(window, controller)
        scroll(controller, to: 0.5, ofRow: 1)
        controller.setSegments([imageSegment("a.png", DiffImagePair(after: side(400, 40)), version: 2), below, last])
        #expect(abs(fraction(controller, ofRow: 1) - 0.5) < 0.01)
    }

    /// The estimate for an image that has not loaded can be taller than it.
    @Test func anImageShorterThanItsPlaceholderKeepsThePlace() {
        let controller = ReviewDocumentController(appearance: ReviewDocumentControllerTests.appearance)
        let window = ReviewDocumentControllerTests.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        let pending = ReviewDocument.segment(
            file: DiffFileSummary(path: "a.png", kind: .modified, isBinary: true), state: nil, collapsed: false, comments: []
        )
        let below = imageSegment("b.png", DiffImagePair(after: side(400, 480))), last = imageSegment("c.png", DiffImagePair(after: side(400, 480)))
        controller.setSegments([pending, below, last])
        ReviewDocumentControllerTests.settle(window, controller)
        scroll(controller, to: 0.9, ofRow: 1)
        controller.setSegments([imageSegment("a.png", DiffImagePair(after: side(400, 10))), below, last])
        #expect(abs(fraction(controller, ofRow: 1) - 0.9) < 0.02)
    }

    /// Drawn beside the scroller the image is short enough to need none, and
    /// at the full width it is too tall.
    @Test func anImageKeepsItsHeightWhetherOrNotTheScrollerShows() {
        let controller = ReviewDocumentController(appearance: ReviewDocumentControllerTests.appearance)
        controller.scrollView.scrollerStyle = .legacy
        let window = ReviewDocumentControllerTests.makeWindow(controller)
        defer {
            window.contentView = nil
            window.close()
        }
        let pair = DiffImagePair(after: side(1000, 500))
        func height(_ width: CGFloat) -> CGFloat {
            ReviewDocumentMetrics.headerHeight
                + ReviewImageLayout(pair, width: width, captionHeight: controller.metrics.lineHeight).height
        }
        let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        let short = height(800 - scroller), tall = height(800)
        #expect(tall - short >= 2)
        controller.setSegments([imageSegment("a.png", pair)])
        let clip = controller.scrollView.contentView
        for (viewport, needsScroller) in [(short - 1, true), (short, false), (tall - 1, false), (tall, false), (short - 1, true)] {
            window.setContentSize(NSSize(width: 800, height: viewport))
            ReviewDocumentControllerTests.settle(window, controller)
            #expect(controller.tableView.rect(ofRow: 1).maxY == short)
            #expect(controller.scrollView.verticalScroller?.isHidden == !needsScroller)
            #expect(clip.bounds.width == (needsScroller ? 800 - scroller : 800))
        }
        #expect(controller.scrollView.scrollerStyle == .legacy)

        // The scroller hides as the view narrows by its width, so the clip
        // stays as wide.
        window.setContentSize(NSSize(width: 800 - scroller, height: tall))
        ReviewDocumentControllerTests.settle(window, controller)
        #expect(clip.bounds.width == 800 - scroller)
        #expect(controller.tableView.rect(ofRow: 1).maxY == height(800 - 2 * scroller))
    }

    private func pair(_ model: ReviewModel, _ path: String) -> DiffImagePair? {
        if case .loaded(.images(let pair), _) = model.contents[path] { pair } else { nil }
    }

    @Test func bitmapsScrolledPastAreDroppedAndLoadAgain() async throws {
        let repository = try Repository([:])
        defer { repository.remove() }
        try repository.write(png(40, 20), to: "a.png")
        try repository.write(png(60, 30), to: "b.png")
        try repository.git("add", ".")
        try repository.git("commit", "-qm", "images")
        let model = ReviewModel(
            source: ReviewSource(directory: repository.root, range: .commits(base: "HEAD~1", head: "HEAD")),
            key: "images", draftStore: nil
        )
        model.imageMemoryLimit = 1
        model.retain()
        defer { model.release() }
        await waitForObservedCondition { model.phase == .loaded }

        model.want(["a.png"])
        await waitForObservedCondition { pair(model, "a.png")?.after?.image != nil }
        model.want(["b.png"])
        await waitForObservedCondition { pair(model, "b.png")?.after?.image != nil }
        #expect(pair(model, "a.png")?.after?.image == nil)
        #expect(pair(model, "a.png")?.after?.pixelSize == CGSize(width: 40, height: 20))

        model.want(["a.png"])
        await waitForObservedCondition { pair(model, "a.png")?.after?.image != nil }
        #expect(pair(model, "b.png")?.after?.image == nil)
    }
}
