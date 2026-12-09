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
                    .id(items[index])
            }
        }
    }
}

/// One image or video, loaded through `RemoteMediaStore` when
/// `RemoteMediaPolicy` allows.
///
/// Sized from its attributes, or its natural size, before the column caps
/// its width. A placeholder of the same size holds its place while it loads,
/// so the layout moves as little as it can. Media from an unknown host waits
/// behind a card until the user asks for it, unless an earlier load left it
/// in the cache. A video too large to download without asking waits behind a
/// card with its size, and media that fails to load becomes a card that
/// opens it in the browser.
struct MarkdownMediaView: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.markdownSourceTrust) private var trust
    @Environment(\.openURL) private var openURL

    let media: MarkdownMedia
    var defaultWidth: CGFloat?

    /// Keyed by the source it was loaded for, so a view handed different
    /// media never shows the previous one's result.
    @State private var loaded: (source: String, entry: RemoteMediaStore.Entry)?
    @State private var consentedSource: String?
    @State private var largeVideoSource: String?

    private enum Phase {
        case loading
        case blocked(host: String)
        case loaded(RemoteMediaStore.Entry)
    }

    private struct LoadKey: Equatable {
        let media: MarkdownMedia
        let mayLoad: Bool
        let allowsLargeVideo: Bool
        let trust: MarkdownSourceTrust
    }

    var body: some View {
        content
            .plumeID(AccessibilityID.markdownMedia, label: media.label, value: stateValue, invoke: activate)
            .animation(.easeOut(duration: 0.2), value: stateValue)
            .task(id: LoadKey(media: media, mayLoad: mayLoad, allowsLargeVideo: allowsLargeVideo, trust: trust)) {
                let source = media.source
                switch phase {
                case .blocked:
                    guard let entry = await RemoteMediaStore.loadCached(media), !Task.isCancelled else { return }
                    loaded = (source, entry)
                case .loading:
                    guard mayLoad else { return }
                    let entry = await RemoteMediaStore.load(media, trust: trust, allowsLargeVideo: allowsLargeVideo)
                    guard !Task.isCancelled else { return }
                    loaded = (source, entry)
                default:
                    return
                }
            }
    }

    private var allowsLargeVideo: Bool { largeVideoSource == media.source }

    private var decision: RemoteMediaPolicy.Decision {
        RemoteMediaPolicy.decision(for: media, trust: trust)
    }

    private var mayLoad: Bool {
        switch decision {
        case .load: true
        case .askFirst: consentedSource == media.source
        case .refuse: false
        }
    }

    /// The cache comes before consent, so media the user already asked for
    /// shows at once after a remount.
    private var phase: Phase {
        if case .refuse = decision { return .loaded(.failed) }
        if let entry = loadedEntry {
            if case .largeVideo = entry, allowsLargeVideo { return .loading }
            return .loaded(entry)
        }
        if case let .askFirst(host) = decision, consentedSource != media.source {
            return .blocked(host: host)
        }
        return .loading
    }

    private var loadedEntry: RemoteMediaStore.Entry? {
        if let loaded, loaded.source == media.source {
            // A large video downloading after the click shows the result of
            // that download, not the card it replaced.
            if case .largeVideo = loaded.entry, allowsLargeVideo {
                return RemoteMediaStore.cached(media).flatMap { if case .largeVideo = $0 { nil } else { $0 } }
            }
            return loaded.entry
        }
        return RemoteMediaStore.cached(media)
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            placeholder
                .transition(.opacity)
        case let .blocked(host):
            blockedCard(host: host)
                .transition(.opacity)
        case let .loaded(.image(image, file, isAnimated)):
            Group {
                if isAnimated {
                    AnimatedImageView(image: image)
                } else {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                }
            }
            .fittedMedia(size(natural: image.size))
            .clipShape(.rect(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius).strokeBorder(colors.divider, lineWidth: 1)
            }
            .contentShape(.rect)
            .onTapGesture { openImage(file) }
            .help(media.link ?? (media.alt.isEmpty ? "Open at full size" : media.alt))
            .accessibilityLabel(media.alt)
            .transition(.opacity)
        case let .loaded(.video(file, naturalSize)):
            VStack(alignment: .leading, spacing: 4) {
                InlineVideoPlayer(file: file)
                    .fittedMedia(size(natural: naturalSize))
                    .clipShape(.rect(cornerRadius: radius))
                if let browserURL {
                    openInBrowserButton(browserURL)
                }
            }
            .transition(.opacity)
        case let .loaded(.largeVideo(bytes)):
            largeVideoCard(bytes: bytes)
                .transition(.opacity)
        case .loaded(.failed):
            failedCard
                .transition(.opacity)
        }
    }

    private func largeVideoCard(bytes: Int64?) -> some View {
        card(symbol: "play.rectangle") {
            Button {
                largeVideoSource = media.source
            } label: {
                if let bytes {
                    Text("Play video (\(bytes.formatted(.byteCount(style: .file))))")
                } else {
                    Text("Play video")
                }
            }
            .buttonStyle(.link)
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

    private func blockedCard(host: String) -> some View {
        card(symbol: media.kind == .video ? "video" : "photo") {
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    consentedSource = media.source
                } label: {
                    Text("Load \(media.kind == .video ? "video" : "image") from \(host)")
                }
                .buttonStyle(.link)
                if !media.alt.isEmpty {
                    Text(media.alt)
                        .lineLimit(2)
                        .emphasis(.secondary)
                }
            }
        }
    }

    private var failedCard: some View {
        card(symbol: failedSymbol) {
            Text(media.label)
                .lineLimit(2)
                .truncationMode(.middle)
                .emphasis(.secondary)
        }
    }

    private func card(symbol: String, @ViewBuilder label: () -> some View) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .emphasis(.secondary)
            label()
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
            RemoteMediaOpener.openInBrowser(url.absoluteString)
        } label: {
            Label("Open in Browser", systemImage: "arrow.up.forward.square")
                .font(typography.caption.font)
        }
        .buttonStyle(.link)
        .plumeID(AccessibilityID.markdownMediaOpenInBrowser, label: media.label) {
            RemoteMediaOpener.openInBrowser(url.absoluteString)
        }
    }

    private var failedSymbol: String {
        switch media.kind {
        case .image: "photo.badge.exclamationmark"
        case .video: "video.slash"
        case .unknown: "paperclip"
        }
    }

    private var stateValue: String {
        switch phase {
        case .loading: "loading"
        case .blocked: "blocked"
        case .loaded(.image): "loaded"
        case .loaded(.video): "video"
        case .loaded(.largeVideo): "large-video"
        case .loaded(.failed): "failed"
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
        switch phase {
        case let .loaded(.image(_, file, _)): openImage(file)
        case .loaded(.failed): browserURL.map { RemoteMediaOpener.openInBrowser($0.absoluteString) }
        case .blocked: consentedSource = media.source
        case .loaded(.largeVideo): largeVideoSource = media.source
        case .loaded(.video), .loading: break
        }
    }

    /// A linked image follows its link, as it does on GitHub, through the
    /// same handler as a link in the markdown's text.
    private func openImage(_ file: URL) {
        if let link = media.link {
            URL(string: link).map { openURL($0) }
        } else {
            RemoteMediaOpener.openImage(file)
        }
    }

    private var radius: CGFloat { 6 }
}

/// An animated GIF or PNG. `Image` draws only the first frame.
struct AnimatedImageView: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> PausingImageView {
        let view = PausingImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.image = image
        return view
    }

    func updateNSView(_ view: PausingImageView, context: Context) {
        if view.image !== image { view.image = image }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PausingImageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: image.size)
    }
}

/// Animates only while it can be seen: in a window that isn't occluded, and
/// not hidden itself or by an ancestor. A hidden tab's chat keeps its rows
/// mounted, and an animation there would redraw every frame for no one.
final class PausingImageView: NSImageView {
    private var occlusionObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        animates = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        animates = false
    }

    isolated deinit {
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = window.map {
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: $0, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateAnimation() }
            }
        }
        updateAnimation()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateAnimation()
    }

    var isVisibleOnScreen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    func updateAnimation() {
        let visible = isVisibleOnScreen
        if animates != visible { animates = visible }
    }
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
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return .zero }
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
/// play, and the player stops when SwiftUI dismantles the view.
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
