#if DEBUG
import AppKit
import AVFoundation
import CoreText
import Foundation

/// Generated media in place of GitHub's attachments, so the pull request
/// fixtures render images and videos with no network and no token.
///
/// The URL says what to make. A last path component containing `video`, or a
/// video extension, makes a short mp4; anything else a PNG labeled with that
/// component. `w` and `h` query items set the pixel size, and a component
/// containing `missing` fails like a 404, and a video named with `large` is
/// 120 MB to the size cap, so it waits for a click. `PLUME_PR_FAKE_DELAY_MS`
/// delays every fetch, so a driver can see the loading state.
nonisolated struct FakeRemoteMediaFetcher: RemoteMediaFetching {
    let directory: URL
    var delay: Duration = .zero

    static let environmentKey = "PLUME_MEDIA_FIXTURE"

    /// Any of the fixture variables selects it, so a pull request fixture's
    /// media never reaches the network.
    static func fromEnvironment(_ environment: [String: String]) -> FakeRemoteMediaFetcher? {
        let keys = [environmentKey, "PLUME_PR_FIXTURE", "PLUME_REVIEW_QUEUE_FIXTURE"]
        guard keys.contains(where: { environment[$0] != nil }) else { return nil }
        let delay = environment["PLUME_PR_FAKE_DELAY_MS"].flatMap(Int.init).map { Duration.milliseconds($0) } ?? .zero
        return FakeRemoteMediaFetcher(
            directory: RemoteMediaDiskCache.directory.deletingLastPathComponent().appending(path: "fake-remote-media"),
            delay: delay
        )
    }

    static let largeVideoBytes: Int64 = 120 << 20

    func cachedFile(for url: URL) -> RemoteMediaFile? {
        RemoteMediaDiskCache.cachedFile(for: url, in: directory).map { RemoteMediaFile(file: $0) }
    }

    func fetch(_ url: URL, videoByteLimit: Int64) async throws -> RemoteMediaFile {
        if delay > .zero { try await Task.sleep(for: delay) }
        let name = url.lastPathComponent
        if name.lowercased().contains("missing") {
            throw RemoteMediaHTTPError(status: 404)
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let isVideo = name.lowercased().contains("video") || MarkdownMedia.hasVideoExtension(url.absoluteString)
        let width = query.first { $0.name == "w" }?.value.flatMap(Int.init) ?? (isVideo ? 640 : 1200)
        let height = query.first { $0.name == "h" }?.value.flatMap(Int.init) ?? (isVideo ? 360 : 800)
        let size = (width: max(16, min(width, 4000)), height: max(16, min(height, 4000)))
        if isVideo, name.lowercased().contains("large"), Self.largeVideoBytes > videoByteLimit {
            throw RemoteMediaTooLarge(bytes: Self.largeVideoBytes, isVideo: true)
        }

        if let cached = RemoteMediaDiskCache.cachedFile(for: url, in: directory) {
            return RemoteMediaFile(file: cached, mimeType: isVideo ? "video/mp4" : "image/png")
        }
        let temporary = FileManager.default.temporaryDirectory.appending(path: "plume-fake-media-\(UUID().uuidString)")
        if isVideo {
            let movie = temporary.appendingPathExtension("mp4")
            try await Self.writeVideo(to: movie, width: size.width, height: size.height, seed: name)
            let file = try RemoteMediaDiskCache.store(movie, for: url, fileExtension: "mp4", in: directory)
            return RemoteMediaFile(file: file, mimeType: "video/mp4", isNew: true)
        }
        guard let png = Self.png(width: size.width, height: size.height, label: name) else {
            throw RemoteMediaError(message: "could not draw a fake image")
        }
        try png.write(to: temporary)
        let file = try RemoteMediaDiskCache.store(temporary, for: url, fileExtension: "png", in: directory)
        return RemoteMediaFile(file: file, mimeType: "image/png", isNew: true)
    }

    /// A hue fixed by the label, so every run draws the same picture.
    static func hue(for seed: String) -> CGFloat {
        var hash: UInt32 = 2_166_136_261
        for byte in seed.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return CGFloat(hash % 360) / 360
    }

    static func png(width: Int, height: Int, label: String) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let color = NSColor(hue: hue(for: label), saturation: 0.45, brightness: 0.85, alpha: 1)
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.6).cgColor)
        context.setLineWidth(CGFloat(max(2, min(width, height) / 100)))
        context.stroke(CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: 8, dy: 8))

        let fontSize = CGFloat(max(14, min(width, height) / 10))
        let attributed = NSAttributedString(string: "\(label)\n\(width)×\(height)", attributes: [
            .font: NSFont.boldSystemFont(ofSize: fontSize),
            .foregroundColor: NSColor.white,
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: CGRect(x: 24, y: 24, width: width - 48, height: height - 48), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil), context)

        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// One second of frames sweeping through hues.
    static func writeVideo(to url: URL, width: Int, height: Int, seed: String) async throws {
        let evenWidth = width - width % 2, evenHeight = height - height % 2
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenWidth,
            AVVideoHeightKey: evenHeight,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: evenWidth,
            kCVPixelBufferHeightKey as String: evenHeight,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RemoteMediaError(message: "could not start writing") }
        writer.startSession(atSourceTime: .zero)

        let frames = 30
        let base = hue(for: seed)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            let hue = (base + CGFloat(frame) / CGFloat(frames) * 0.3).truncatingRemainder(dividingBy: 1)
            fill(buffer, with: NSColor(hue: hue, saturation: 0.55, brightness: 0.8, alpha: 1))
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? RemoteMediaError(message: "could not write the video") }
    }

    private static func fill(_ buffer: CVPixelBuffer, with color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let pixel: [UInt8] = [
            UInt8(rgb.blueComponent * 255), UInt8(rgb.greenComponent * 255), UInt8(rgb.redComponent * 255), 255,
        ]
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        for row in 0..<height {
            let line = base.advanced(by: row * rowBytes).assumingMemoryBound(to: UInt8.self)
            for column in 0..<width {
                let offset = column * 4
                line[offset] = pixel[0]
                line[offset + 1] = pixel[1]
                line[offset + 2] = pixel[2]
                line[offset + 3] = pixel[3]
            }
        }
    }
}
#endif
