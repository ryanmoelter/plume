import AppKit
import AVFoundation
import AVKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Plume

/// A media tab's file: read off the main actor at full resolution, read again
/// when it changes, and kept on screen until a newer version has loaded.
@MainActor
@Suite(.hangGuard)
struct FileMediaDocumentTests {
    private static func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "FileMediaDocumentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    private static func document(_ url: URL) -> FileMediaDocument {
        FileMediaDocument(path: url.path, debounce: .zero, retryDelay: .zero)
    }

    private static func writePNG(_ width: Int, _ height: Int, dpi: Double = 72, to url: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        let properties = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties)
        #expect(CGImageDestinationFinalize(destination))
        try (data as Data).write(to: url, options: .atomic)
    }

    private static func pixelWidth(_ document: FileMediaDocument) -> Int? {
        guard case .image(let image, _) = document.phase else { return nil }
        return image.representations.compactMap { $0.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width }.max()
    }

    /// Wider than the 1600 pixels the chat downsamples to.
    @Test func anImageKeepsEveryPixel() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try Self.writePNG(2400, 1200, to: url)
            let document = Self.document(url)
            #expect(document.phase.word == "loading")

            await document.checkDisk()

            #expect(document.phase.word == "image")
            #expect(Self.pixelWidth(document) == 2400)
            #expect(document.phase.naturalSize == CGSize(width: 2400, height: 1200))
        }
    }

    @Test(arguments: [(72.0, 400.0), (36, 400), (96, 300), (144, 200), (300, 200)])
    func theFilesResolutionSetsItsSizeUpToRetina(dpi: Double, width: Double) {
        let scale = ImageNaturalSize.pointsPerPixel([kCGImagePropertyDPIWidth: dpi])
        #expect(ImageNaturalSize.size(pixels: CGSize(width: 400, height: 1), pointsPerPixel: scale) == CGSize(width: width, height: 1))
        #expect(ImageNaturalSize.pointsPerPixel([:]) == 1)
    }

    @Test func aRetinaScreenshotDrawsAtHalfItsPixels() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try Self.writePNG(400, 200, dpi: 144, to: url)
            let document = Self.document(url)
            await document.checkDisk()
            #expect(document.phase.naturalSize == CGSize(width: 200, height: 100))
            #expect(Self.pixelWidth(document) == 400)
        }
    }

    /// The sizes in points are far from the pixels, so no display scale can
    /// turn one into the other.
    @Test func anImagesPixelSizeIgnoresItsSizeInPoints() throws {
        func image(_ width: Int, _ height: Int) throws -> CGImage {
            try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage())
        }
        let single = NSImage(cgImage: try image(400, 200), size: NSSize(width: 50, height: 25))
        #expect(single.decodedPixelSize == CGSize(width: 400, height: 200))

        let several = NSImage(size: NSSize(width: 16, height: 16))
        for side in [32, 512, 64] {
            several.addRepresentation(NSBitmapImageRep(cgImage: try image(side, side)))
        }
        #expect(several.decodedPixelSize == CGSize(width: 512, height: 512))

        #expect(NSImage(size: NSSize(width: 30, height: 20)).decodedPixelSize == CGSize(width: 30, height: 20))
    }

    @Test func anAnimationAnSVGAndAVideoLoad() async throws {
        try await Self.withFolder { folder in
            let gif = folder.appending(path: "loop.gif"), svg = folder.appending(path: "logo.svg"), video = folder.appending(path: "demo.mp4")
            try #require(FakeRemoteMediaFetcher.animatedGIF(width: 40, height: 20, label: "x")).write(to: gif)
            try Data(FakeRemoteMediaFetcher.svg(width: 60, height: 30, label: "x").utf8).write(to: svg)
            try await FakeRemoteMediaFetcher.writeVideo(to: video, width: 64, height: 32, seed: "x")
            var documents: [FileMediaDocument] = []
            for url in [gif, svg, video] {
                let document = Self.document(url)
                await document.checkDisk()
                documents.append(document)
            }
            #expect(documents.map(\.phase.word) == ["animated", "image", "video"])
            #expect(documents[1].phase.naturalSize == CGSize(width: 60, height: 30))
            guard case .video(let player, _) = documents[2].phase else { return }
            #expect(player.timeControlStatus == .paused)
        }
    }

    @Test func aChangedFileLoadsAgainAndAnUnchangedOneDoesNot() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try Self.writePNG(20, 10, to: url)
            let document = Self.document(url)
            await document.checkDisk()
            await document.checkDisk()
            #expect(document.loadCount == 1)

            try Self.writePNG(40, 10, to: url)
            await document.checkDisk()

            #expect(document.loadCount == 2)
            #expect(Self.pixelWidth(document) == 40)
        }
    }

    @Test func aDeletedFileReadsMissingUntilItReturns() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try Self.writePNG(20, 10, to: url)
            let document = Self.document(url)
            await document.checkDisk()

            try FileManager.default.removeItem(at: url)
            await document.checkDisk()
            #expect(document.phase.word == "missing")

            try Self.writePNG(30, 10, to: url)
            await document.checkDisk()
            #expect(Self.pixelWidth(document) == 30)
        }
    }

    @Test func aFileThatIsNoImageFailsAndRecovers() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try Data("not an image".utf8).write(to: url)
            let document = Self.document(url)
            await document.checkDisk()
            #expect(document.phase.word == "failed")

            try Self.writePNG(20, 10, to: url)
            await document.checkDisk()
            #expect(document.phase.word == "image")
        }
    }

    @Test func aFailureSaysWhetherTheImageIsTooLarge() async throws {
        try await Self.withFolder { folder in
            let files: [(name: String, data: Data, failure: FileMediaFailure)] = [
                ("huge.png", try MarkdownMediaTests.blankPNG(width: 12_000, height: 10_000), .tooLarge),
                ("a.svg", Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20000" height="20000"/>"#.utf8), .tooLarge),
                ("a.png", Data("not an image".utf8), .unreadable),
                ("b.svg", Data("not an image".utf8), .unreadable),
            ]
            for file in files {
                let url = folder.appending(path: file.name)
                try file.data.write(to: url)
                let document = Self.document(url)
                await document.checkDisk()
                guard case .failed(let failure) = document.phase else {
                    Issue.record("\(file.name) is \(document.phase.word)")
                    continue
                }
                #expect(failure == file.failure, "\(file.name)")
            }
        }
    }

    @Test func aFolderNamedLikeAnImageFails() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let document = Self.document(url)
            await document.checkDisk()
            #expect(document.phase.word == "failed")
        }
    }

    @Test func rewritingASymlinksTargetLoadsAgain() async throws {
        try await Self.withFolder { folder in
            let target = folder.appending(path: "target.png"), link = folder.appending(path: "link.png")
            try Self.writePNG(20, 10, to: target)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let document = Self.document(link)
            await document.checkDisk()

            try Self.writePNG(40, 10, to: target)
            await document.checkDisk()
            #expect(Self.pixelWidth(document) == 40)
        }
    }

    /// The write is atomic, so the watched file is replaced, not edited.
    @Test func aShownDocumentFollowsItsFile() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "shot.png")
            try Self.writePNG(20, 10, to: url)
            let document = Self.document(url)
            document.didAppear()
            defer { document.didDisappear() }
            await waitForObservedCondition { document.loadCount == 1 }

            try Self.writePNG(40, 10, to: url)
            await waitForObservedCondition { document.loadCount == 2 }

            #expect(Self.pixelWidth(document) == 40)
        }
    }

    /// The tab is hidden before its image has decoded.
    @Test func anImageThatLoadsHiddenCountsTowardTheLimit() async throws {
        try await Self.withFolder { folder in
            // Room for one of them.
            let store = FileMediaStore(hiddenLimit: 50_000)
            var documents: [FileMediaDocument] = []
            for name in ["a", "b"] {
                let url = folder.appending(path: "\(name).png")
                try Self.writePNG(100, 100, to: url)
                let id = UUID()
                let document = store.show(tabID: id, path: url.path)
                store.hide(tabID: id, document)
                await document.checkDisk()
                documents.append(document)
            }
            #expect(documents.map(\.phase.word) == ["loading", "image"])
            #expect(documents.allSatisfy { $0.loadCount > 0 })
        }
    }

    /// Another window may still play the tab's own player.
    @Test func dismantlingAVideoPausesOnlyAPlayerItsViewMade() async throws {
        try await Self.withFolder { folder in
            let url = folder.appending(path: "demo.mp4")
            try await FakeRemoteMediaFetcher.writeVideo(to: url, width: 64, height: 32, seed: "x")
            for owned in [true, false] {
                let player = AVPlayer(url: url)
                player.isMuted = true
                player.play()
                let view = AVPlayerView()
                view.player = player
                let coordinator = InlineVideoPlayer.Coordinator()
                coordinator.ownsPlayer = owned
                InlineVideoPlayer.dismantleNSView(view, coordinator: coordinator)
                #expect(player.rate == (owned ? 0 : 1))
                #expect(view.player == nil)
                player.pause()
            }
        }
    }

    @Test func hiddenImagesPastTheLimitAreReleasedLongestHiddenFirst() async throws {
        try await Self.withFolder { folder in
            // Each decodes to at least 100 × 100 × 4 bytes, so two fit.
            let store = FileMediaStore(hiddenLimit: 100_000)
            var shown: [(id: UUID, document: FileMediaDocument)] = []
            for name in ["a", "b", "c"] {
                let url = folder.appending(path: "\(name).png")
                try Self.writePNG(100, 100, to: url)
                let id = UUID()
                let document = store.show(tabID: id, path: url.path)
                await document.loaded()
                shown.append((id, document))
            }
            for entry in shown { store.hide(tabID: entry.id, entry.document) }
            #expect(shown.map(\.document.phase.word) == ["loading", "image", "image"])

            let again = store.show(tabID: shown[0].id, path: shown[0].document.path)
            #expect(again === shown[0].document)
            await again.loaded()
            #expect(again.phase.word == "image")

            store.forget(tabID: shown[0].id)
            #expect(store.existingDocument(for: shown[0].id) == nil)
        }
    }
}
