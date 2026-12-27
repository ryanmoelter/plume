import Foundation

/// An inline image from a transcript, kept as its undecoded base64 payload.
///
/// Decoding is deferred to the render path (`ChatImageCache`), because a
/// screenshot-heavy session holds tens of megabytes of pixels and only a
/// screenful is ever on display.
nonisolated struct ChatImage: Equatable, Codable, Sendable {
    /// The largest base64 payload worth carrying. Above this the image
    /// renders as a placeholder — a transcript with a dozen full-screen
    /// captures would otherwise dominate both parse time and memory.
    static let maxBase64Length = 8 * 1024 * 1024

    let mediaType: String
    let base64: String

    var isOversized: Bool { base64.utf8.count > Self.maxBase64Length }

    /// Whether only the image's place was saved, because its data had no room.
    var isNotSaved: Bool { base64.isEmpty }

    /// Why the chat shows a placeholder for an image it can't draw.
    var missingReason: String {
        if isNotSaved { return "Image not saved" }
        return isOversized ? "Image too large to show" : "Image could not be decoded"
    }

    /// Roughly the decoded byte count; base64 carries 3 bytes per 4 characters.
    var approximateByteCount: Int { base64.count / 4 * 3 }
}
