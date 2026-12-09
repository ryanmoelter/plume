import AppKit
import AVKit
import SwiftUI

/// A run of images and videos, side by side while they fit and wrapping when
/// they don't, the way GitHub lays out inline images.
struct MarkdownMediaGroup: View {
    let items: [MarkdownMedia]
    /// The width an item without size attributes takes, for a table cell,
    /// where a natural-size screenshot would stretch the column.
    var defaultWidth: CGFloat?

    var body: some View {
        MediaFlowLayout(spacing: 8) {
            ForEach(items.indices, id: \.self) { index in
                MarkdownMediaView(media: items[index], defaultWidth: defaultWidth)
            }
        }
    }
}

/// One image or video, loaded through `RemoteMediaStore`.
///
/// Sized from its attributes, or its natural size, before the column caps
/// its width. A placeholder of the same size holds its place while it loads,
/// so the layout moves as little as it can. Media that fails to load becomes
/// a card that opens it in the browser.
struct MarkdownMediaView: View, ThemedView {
    @Environment(\.theme) var theme

    let media: MarkdownMedia
    var defaultWidth: CGFloat?

    @State private var entry: RemoteMediaStore.Entry?

    init(media: MarkdownMedia, defaultWidth: CGFloat? = nil) {
        self.media = media
        self.defaultWidth = defaultWidth
        _entry = State(initialValue: RemoteMediaStore.cached(media))
    }

    var body: some View {
        content
            .plumeID(AccessibilityID.markdownMedia, label: media.label, value: stateValue, invoke: activate)
            .animation(.easeOut(duration: 0.2), value: stateValue)
            .task(id: media) {
                guard entry == nil else { return }
                entry = await RemoteMediaStore.load(media)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch entry {
        case nil:
            placeholder
                .transition(.opacity)
        case let .image(image, file):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .fittedMedia(size(natural: image.size))
                .clipShape(.rect(cornerRadius: radius))
                .overlay {
                    RoundedRectangle(cornerRadius: radius).strokeBorder(colors.divider, lineWidth: 1)
                }
                .contentShape(.rect)
                .onTapGesture { open(file) }
                .help(media.alt.isEmpty ? "Open at full size" : media.alt)
                .accessibilityLabel(media.alt)
                .transition(.opacity)
        case let .video(file, naturalSize):
            VStack(alignment: .leading, spacing: 4) {
                InlineVideoPlayer(file: file)
                    .fittedMedia(size(natural: naturalSize))
                    .clipShape(.rect(cornerRadius: radius))
                if let browserURL {
                    openInBrowserButton(browserURL)
                }
            }
            .transition(.opacity)
        case .failed:
            failedCard
                .transition(.opacity)
        }
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(colors.surfaceTint)
            .overlay {
                Image(systemName: media.kind == .video ? "video" : "photo")
                    .font(typography.bodyLarge.font)
                    .emphasis(.subtle)
            }
            .fittedMedia(size(natural: nil))
            .accessibilityLabel(media.alt.isEmpty ? "Loading media" : media.alt)
    }

    private var failedCard: some View {
        HStack(spacing: 8) {
            Image(systemName: failedSymbol)
                .emphasis(.secondary)
            Text(media.label)
                .lineLimit(2)
                .truncationMode(.middle)
                .emphasis(.secondary)
            if let browserURL {
                openInBrowserButton(browserURL)
            }
        }
        .font(typography.caption.font)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(colors.surfaceTint, in: .rect(cornerRadius: radius))
        .help(media.source)
    }

    private func openInBrowserButton(_ url: URL) -> some View {
        Button {
            openInBrowser(url)
        } label: {
            Label("Open in Browser", systemImage: "arrow.up.forward.square")
                .font(typography.caption.font)
        }
        .buttonStyle(.link)
        .plumeID(AccessibilityID.markdownMediaOpenInBrowser, label: media.label) { openInBrowser(url) }
    }

    private var failedSymbol: String {
        switch media.kind {
        case .image: "photo.badge.exclamationmark"
        case .video: "video.slash"
        case .unknown: "paperclip"
        }
    }

    private var stateValue: String {
        switch entry {
        case nil: "loading"
        case .image: "loaded"
        case .video: "video"
        case .failed: "failed"
        }
    }

    private var browserURL: URL? {
        RemoteMediaLocation(media.source)?.browserURL
    }

    private func size(natural: CGSize?) -> CGSize {
        guard let defaultWidth, media.width == nil, media.height == nil else {
            return media.displaySize(natural: natural)
        }
        let aspect = natural.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil } ?? 4 / 3
        return CGSize(width: defaultWidth, height: defaultWidth / aspect)
    }

    private func activate() {
        switch entry {
        case let .image(_, file): open(file)
        case .failed: browserURL.map(openInBrowser)
        case .video, nil: break
        }
    }

    /// Off the main thread, because `NSWorkspace` blocks its caller while
    /// Launch Services starts the viewer.
    private func open(_ file: URL) {
        Task.detached(priority: .userInitiated) { NSWorkspace.shared.open(file) }
    }

    private func openInBrowser(_ url: URL) {
        Task.detached(priority: .userInitiated) { NSWorkspace.shared.open(url) }
    }

    private var radius: CGFloat { 6 }
}

extension View {
    /// Draws at `size`, scaled down to fit a narrower column.
    func fittedMedia(_ size: CGSize) -> some View {
        FittedMediaLayout(size: size) { self }
    }
}

/// Takes its full size when the proposal allows, and otherwise the proposed
/// width at the same aspect ratio. An unspecified proposal, which is how
/// `TableLayout` measures a cell, gets the full size.
struct FittedMediaLayout: Layout {
    let size: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        fitted(to: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }

    func fitted(to available: CGFloat?) -> CGSize {
        guard size.width > 0, size.height > 0 else { return .zero }
        guard let available, available.isFinite, available < size.width else { return size }
        let width = max(available, 0)
        return CGSize(width: width, height: size.height * width / size.width)
    }
}

/// Places items left to right and wraps them onto a new row when the next
/// one would overflow. An item wider than the whole row takes the row's
/// width.
struct MediaFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat?) -> [Row] {
        let limit = width.flatMap { $0.isFinite ? $0 : nil }
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: limit, height: nil))
            let needed = row.items.isEmpty ? size.width : row.width + spacing + size.width
            if let limit, !row.items.isEmpty, needed > limit {
                rows.append(row)
                row = Row()
            }
            row.width = row.items.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.items.append((index, size))
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

/// AVKit's player with inline controls. Nothing plays until the user presses
/// play, and the player stops when the view leaves the window.
struct InlineVideoPlayer: NSViewRepresentable {
    let file: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = AVPlayer(url: file)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if (view.player?.currentItem?.asset as? AVURLAsset)?.url != file {
            view.player = AVPlayer(url: file)
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
