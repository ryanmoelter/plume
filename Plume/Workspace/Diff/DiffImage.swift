import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// A changed image's two sides. An added file has no `before`, and a deleted
/// one no `after`.
nonisolated struct DiffImagePair: Hashable, Sendable {
    var before: DiffImageSide?
    var after: DiffImageSide?
    /// A rename that kept every byte, held as `after` alone.
    var isUnchanged = false

    var decodedBytes: Int { (before?.decodedBytes ?? 0) + (after?.decodedBytes ?? 0) }

    /// The same pair without its bitmaps, which keeps its layout.
    var withoutPixels: DiffImagePair {
        DiffImagePair(before: before?.withoutPixels, after: after?.withoutPixels, isUnchanged: isUnchanged)
    }
}

/// One side of a changed image: its bitmap, or why it has none. Sides compare
/// by the file's hash, never by pixels.
nonisolated struct DiffImageSide: Hashable, Sendable {
    enum Content: Hashable, Sendable {
        /// Nil once dropped to save memory.
        case image(width: Int, height: Int, pixels: Pixels?)
        /// Over the byte cap, or claiming more pixels than fit in memory.
        case tooLarge
        /// The file is a Git LFS pointer, not the image it stands for.
        case lfsPointer
        case unreadable
    }

    /// A downsampled bitmap, equal to any other so that sides compare by hash.
    struct Pixels: Hashable, Sendable {
        let image: CGImage

        static func == (lhs: Pixels, rhs: Pixels) -> Bool { true }
        func hash(into hasher: inout Hasher) {}
    }

    let content: Content
    /// The file's size. For an LFS pointer, the size of the file it names.
    var byteCount: Int?
    /// SHA-256 in hex, which is also how an LFS pointer names its file.
    var hash: String?
    /// From the file's resolution. See `ImageNaturalSize`.
    var pointsPerPixel: CGFloat = 1

    /// In points, before the row scales it.
    var naturalSize: CGSize? {
        pixelSize.map { ImageNaturalSize.size(pixels: $0, pointsPerPixel: pointsPerPixel) }
    }

    var pixelSize: CGSize? {
        guard case .image(let width, let height, _) = content else { return nil }
        return CGSize(width: width, height: height)
    }

    var image: CGImage? {
        guard case .image(_, _, let pixels) = content else { return nil }
        return pixels?.image
    }

    var decodedBytes: Int { image.map { $0.bytesPerRow * $0.height } ?? 0 }

    var withoutPixels: DiffImageSide {
        guard case .image(let width, let height, _) = content else { return self }
        return DiffImageSide(content: .image(width: width, height: height, pixels: nil), byteCount: byteCount, hash: hash, pointsPerPixel: pointsPerPixel)
    }

    static let unreadable = DiffImageSide(content: .unreadable)

    /// The longest a bitmap's sides get: twice the points a review draws one
    /// at, on a wide pane.
    static let maxPixels = CGSize(width: 2400, height: 960)

    init(content: Content, byteCount: Int? = nil, hash: String? = nil, pointsPerPixel: CGFloat = 1) {
        self.content = content
        self.pointsPerPixel = pointsPerPixel
        self.byteCount = byteCount
        self.hash = hash
    }

    /// Decodes `data`, downsampled to fit `maxPixels`. The header is read
    /// first, so an image claiming too many pixels is never decoded.
    init(decoding data: Data) {
        if let pointer = GitLFSPointer(data) {
            self.init(content: .lfsPointer, byteCount: pointer.size, hash: pointer.oid)
            return
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let (content, pointsPerPixel) = Self.decode(data)
        self.init(content: content, byteCount: data.count, hash: hash, pointsPerPixel: pointsPerPixel)
    }

    private static func decode(_ data: Data) -> (Content, pointsPerPixel: CGFloat) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let storedWidth = properties[kCGImagePropertyPixelWidth] as? Int,
              let storedHeight = properties[kCGImagePropertyPixelHeight] as? Int
        else { return (.unreadable, 1) }
        guard RemoteMediaLimits.budget(frames: 1, width: storedWidth, height: storedHeight) != .refuse else { return (.tooLarge, 1) }
        // Orientations 5 to 8 turn the image a quarter.
        let isTurned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let width = isTurned ? storedHeight : storedWidth
        let height = isTurned ? storedWidth : storedHeight
        let scale = min(1, maxPixels.width / CGFloat(width), maxPixels.height / CGFloat(height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int((CGFloat(max(width, height)) * scale).rounded(.up))),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return (.unreadable, 1) }
        return (.image(width: width, height: height, pixels: Pixels(image: image)), ImageNaturalSize.pointsPerPixel(properties))
    }
}

/// The text file Git LFS commits in place of a large one.
nonisolated struct GitLFSPointer: Equatable, Sendable {
    let oid: String?
    let size: Int?

    init?(_ data: Data) {
        guard data.count < 1024, data.starts(with: Data("version https://git-lfs.github.com/spec/".utf8)) else { return nil }
        var fields: [Substring: Substring] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        oid = fields["oid"].flatMap { $0.hasPrefix("sha256:") ? String($0.dropFirst(7)) : nil }
        size = fields["size"].flatMap { Int($0) }
    }
}

nonisolated extension GitDiffEngine {
    /// Above this many bytes an image shows its size instead.
    static let imageByteLimit = 32 * 1024 * 1024

    /// Both sides of a changed file named as an image. Nil when neither side
    /// turns out to be one, such as a symlink or a pair of LFS pointers, so
    /// the file loads the way any other does.
    static func imageContent(
        for file: DiffFileSummary,
        in range: ResolvedDiffRange,
        byteLimit: Int = imageByteLimit
    ) -> DiffFileContent? {
        guard file.isNamedAsRasterImage else { return nil }
        var pair = DiffImagePair()
        if file.kind != .added {
            pair.before = imageSide(blob: "\(range.baseCommit):\(file.oldPath ?? file.path)", in: range, byteLimit: byteLimit)
        }
        if file.kind != .deleted {
            pair.after = range.revisions.count < 2
                ? imageSide(file: URL(fileURLWithPath: range.repositoryRoot).appending(path: file.path), byteLimit: byteLimit)
                : imageSide(blob: "\(range.revisions[1]):\(file.path)", in: range, byteLimit: byteLimit)
        }
        guard [pair.before, pair.after].contains(where: { side in
            switch side?.content {
            case .image, .tooLarge: true
            case .lfsPointer, .unreadable, nil: false
            }
        }) else { return nil }
        if let before = pair.before?.hash, before == pair.after?.hash {
            // The same bytes under the same name: only the mode changed.
            guard file.kind == .renamed else { return .empty }
            pair = DiffImagePair(after: pair.after?.pixelSize == nil ? pair.before : pair.after, isUnchanged: true)
        }
        return .images(pair)
    }

    /// Asks for the size first, so a huge blob is never read.
    private static func imageSide(blob: String, in range: ResolvedDiffRange, byteLimit: Int) -> DiffImageSide {
        guard let text = try? GitRunner.run(["cat-file", "-s", blob], in: range.repositoryRoot), let size = Int(text)
        else { return .unreadable }
        guard size <= byteLimit else { return DiffImageSide(content: .tooLarge, byteCount: size) }
        guard let data = try? GitRunner.runData(["cat-file", "blob", blob], in: range.repositoryRoot) else { return .unreadable }
        return DiffImageSide(decoding: data)
    }

    /// Opened without following a symlink or waiting on a FIFO, then checked,
    /// so nothing but a regular file is ever read.
    private static func imageSide(file: URL, byteLimit: Int) -> DiffImageSide {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unreadable }
        guard info.st_size <= byteLimit else { return DiffImageSide(content: .tooLarge, byteCount: Int(info.st_size)) }
        guard let data = try? handle.read(upToCount: byteLimit) else { return .unreadable }
        return DiffImageSide(decoding: data)
    }
}
