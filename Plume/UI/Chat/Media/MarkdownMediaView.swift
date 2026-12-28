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
        MediaFlowLayout(spacing: Spacing.xs) {
            ForEach(items.indices, id: \.self) { index in
                MarkdownMediaView(media: items[index], defaultWidth: defaultWidth)
                    .id(items[index])
            }
        }
    }
}

/// What a `MarkdownMediaView` has loaded and what the user has allowed for
/// one source. The view draws only from this, never from the store, so an
/// entry the store evicts after it loaded stays on screen.
struct MarkdownMediaLoadState {
    enum Phase {
        case loading
        case blocked(host: String)
        case loaded(RemoteMediaStore.Entry)
    }

    /// What the view's task should ask the store for.
    enum Work: Equatable {
        case none
        /// Only what an earlier load left, for media waiting on consent.
        case loadCached
        case load(allowsLargeVideo: Bool)
        /// A local file drawn from the cache, read again if it changed.
        case revalidate(LocalFileStamp?)
    }

    let source: String
    private(set) var entry: RemoteMediaStore.Entry?
    private(set) var freshness: RemoteMediaStore.Freshness
    private(set) var consented = false
    private(set) var allowsLargeVideo = false
    /// Moves with every change, so a result from work started before one is
    /// dropped instead of replacing what came after it.
    private(set) var generation = 0

    /// `cached` is the store's entry when the view appears, so media loaded
    /// before draws at once.
    init(source: String, cached: RemoteMediaStore.Entry?, freshness: RemoteMediaStore.Freshness = .settled) {
        self.source = source
        entry = cached
        self.freshness = freshness
    }

    /// The entry comes before consent, so media the user already asked for
    /// shows at once after a remount.
    func phase(_ decision: RemoteMediaPolicy.Decision) -> Phase {
        if case .refuse = decision { return .loaded(.failed) }
        if let entry {
            if case .largeVideo = entry, allowsLargeVideo { return .loading }
            return .loaded(entry)
        }
        if case let .askFirst(host) = decision, !consented { return .blocked(host: host) }
        return .loading
    }

    func work(_ decision: RemoteMediaPolicy.Decision) -> Work {
        switch phase(decision) {
        case .blocked: return .loadCached
        case .loading: return mayLoad(decision) ? .load(allowsLargeVideo: allowsLargeVideo) : .none
        case .loaded:
            if case let .local(stamp) = freshness, mayLoad(decision) { return .revalidate(stamp) }
            return .none
        }
    }

    private func mayLoad(_ decision: RemoteMediaPolicy.Decision) -> Bool {
        switch decision {
        case .load: true
        case .askFirst: consented
        case .refuse: false
        }
    }

    /// The driver-facing name of the phase.
    func stateValue(_ decision: RemoteMediaPolicy.Decision) -> String {
        switch phase(decision) {
        case .loading: "loading"
        case .blocked: "blocked"
        case .loaded(.image): "loaded"
        case .loaded(.video): "video"
        case .loaded(.largeVideo): "large-video"
        case .loaded(.failed): "failed"
        }
    }

    mutating func consent() {
        consented = true
        generation += 1
    }

    /// Playing is consent too: a large video cached from an earlier load
    /// shows its card before the host was ever allowed.
    mutating func playLargeVideo() {
        consented = true
        allowsLargeVideo = true
        generation += 1
    }

    /// `generation` is the state's own when the work producing `entry` began.
    mutating func finish(_ entry: RemoteMediaStore.Entry, startedAt generation: Int) {
        guard generation == self.generation else { return }
        self.entry = entry
        freshness = .settled
        self.generation += 1
    }

    /// The local file still matches what is drawn.
    mutating func confirmFresh(startedAt generation: Int) {
        guard generation == self.generation else { return }
        freshness = .settled
        self.generation += 1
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
    @Environment(\.chatLinkTabID) private var linkTabID

    let media: MarkdownMedia
    var defaultWidth: CGFloat?

    @State private var state: MarkdownMediaLoadState

    init(media: MarkdownMedia, defaultWidth: CGFloat? = nil) {
        self.media = media
        self.defaultWidth = defaultWidth
        let cached = RemoteMediaStore.cachedEntry(media)
        _state = State(initialValue: MarkdownMediaLoadState(
            source: media.source,
            cached: cached?.entry,
            freshness: cached?.freshness ?? .settled
        ))
    }

    private struct LoadKey: Equatable {
        let media: MarkdownMedia
        let trust: MarkdownSourceTrust
        let work: MarkdownMediaLoadState.Work
    }

    var body: some View {
        content
            .plumeID(AccessibilityID.markdownMedia, label: media.label, value: current.stateValue(decision), invoke: activate)
            .animation(.easeOut(duration: 0.2), value: current.stateValue(decision))
            .task(id: LoadKey(media: media, trust: trust, work: current.work(decision))) {
                let media = media
                let generation = current.generation
                let entry: RemoteMediaStore.Entry?
                switch current.work(decision) {
                case .none: return
                case .loadCached: entry = await RemoteMediaStore.loadCached(media)
                case let .load(allowsLargeVideo):
                    entry = await RemoteMediaStore.load(media, trust: trust, allowsLargeVideo: allowsLargeVideo)
                case let .revalidate(stamp):
                    let changed = await RemoteMediaStore.revalidate(media, against: stamp)
                    guard !Task.isCancelled else { return }
                    if let changed {
                        update { $0.finish(changed.entry, startedAt: generation) }
                    } else {
                        update { $0.confirmFresh(startedAt: generation) }
                    }
                    return
                }
                guard let entry, !Task.isCancelled else { return }
                update { $0.finish(entry, startedAt: generation) }
            }
    }

    /// The state for the media shown now. A view handed different media
    /// starts over rather than showing the previous one's result.
    private var current: MarkdownMediaLoadState {
        state.source == media.source ? state : MarkdownMediaLoadState(source: media.source, cached: nil)
    }

    private func update(_ change: (inout MarkdownMediaLoadState) -> Void) {
        var next = current
        change(&next)
        state = next
    }

    private var decision: RemoteMediaPolicy.Decision {
        RemoteMediaPolicy.decision(for: media, trust: trust)
    }

    private var phase: MarkdownMediaLoadState.Phase {
        current.phase(decision)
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
            .help(imageHelp)
            .accessibilityLabel(media.alt)
            .modifier(RevealLocalMediaMenu(entries: menuEntries(revealing: file, isVideo: false), label: media.label))
            .transition(.opacity)
        case let .loaded(.video(file, naturalSize)):
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                InlineVideoPlayer(file: file, menuEntries: menuEntries(revealing: file, isVideo: true))
                    .fittedMedia(size(natural: naturalSize))
                    .clipShape(.rect(cornerRadius: radius))
                    // The player shows the menu itself.
                    .background {
                        RowMenuItemRegistrations(entries: menuEntries(revealing: file, isVideo: true), label: media.label)
                    }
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
                update { $0.playLargeVideo() }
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
            VStack(alignment: .leading, spacing: Spacing.xxxs) {
                Button {
                    update { $0.consent() }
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
        HStack(spacing: Spacing.xs) {
            Image(systemName: symbol)
                .emphasis(.secondary)
            label()
            if let browserURL {
                openInBrowserButton(browserURL)
            }
        }
        .font(typography.caption.font)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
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
        case .blocked: update { $0.consent() }
        case .loaded(.largeVideo): update { $0.playLargeVideo() }
        case .loaded(.video), .loading: break
        }
    }

    /// A linked image follows its link, as it does on GitHub, through the
    /// same handler as a link in the markdown's text.
    private func openImage(_ file: URL) {
        switch MarkdownImageClick(media, trust: trust, commandHeld: NSEvent.modifierFlags.contains(.command)) {
        case let .followLink(link): URL(string: link).map { openURL($0) }
        case .openTab: ChatLinkOpener.openImage(file, besideTab: linkTabID)
        case .openViewer: RemoteMediaOpener.openImage(file)
        }
    }

    /// A remote image's file is in the cache, so it offers nothing to reveal.
    private func menuEntries(revealing file: URL, isVideo: Bool) -> [RowMenu.Entry] {
        guard trust == .local, case .file = RemoteMediaLocation(media.source) else { return [] }
        let linkTabID = linkTabID
        return [
            .action("Open", AccessibilityID.markdownMediaOpenItem, isEnabled: true) {
                // Neither falls back to Finder for a type a file tab can't show.
                if isVideo {
                    ChatLinkOpener.openSentFile(file, commandHeld: false, besideTab: linkTabID)
                } else {
                    ChatLinkOpener.openImage(file, besideTab: linkTabID)
                }
            },
            .action("Reveal in Finder", AccessibilityID.markdownMediaRevealItem, isEnabled: true) {
                ChatLinkOpener.reveal(file)
            }
        ]
    }

    private var imageHelp: String {
        if let link = media.link { return link }
        guard case .openTab = MarkdownImageClick(media, trust: trust, commandHeld: false) else {
            return media.alt.isEmpty ? "Open at full size" : media.alt
        }
        let action = "Open in a tab, or ⌘-click to open in the image viewer"
        return media.alt.isEmpty ? action : "\(media.alt)\n\(action)"
    }

    private var radius: CGFloat { CornerRadius.medium }
}

private struct RevealLocalMediaMenu: ViewModifier {
    let entries: [RowMenu.Entry]
    let label: String

    func body(content: Content) -> some View {
        content
            .contextMenu { RowMenuItems(entries: entries) }
            .background { RowMenuItemRegistrations(entries: entries, label: label) }
    }
}

/// What clicking a loaded image does.
nonisolated enum MarkdownImageClick: Equatable {
    case followLink(String)
    /// A tab of the task on screen, or the viewer when none can take one.
    case openTab
    case openViewer

    /// Only a local file opens as a tab: a remote image's file is in the
    /// cache, which may evict it while the tab is open.
    init(_ media: MarkdownMedia, trust: MarkdownSourceTrust, commandHeld: Bool) {
        if let link = media.link {
            self = .followLink(link)
        } else if case .file = RemoteMediaLocation(media.source), trust == .local, !commandHeld {
            self = .openTab
        } else {
            self = .openViewer
        }
    }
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
/// play, and a player the view made stops when SwiftUI dismantles the view.
struct InlineVideoPlayer: NSViewRepresentable {
    let file: URL
    /// One the caller keeps across mounts, already holding `file`. Without
    /// it, the view makes its own. The caller stops it, since another window
    /// may still show it.
    var player: AVPlayer?
    var menuEntries: [RowMenu.Entry] = []

    final class Coordinator {
        var ownsPlayer = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = MenuPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = player ?? AVPlayer(url: file)
        context.coordinator.ownsPlayer = player == nil
        view.menu = menuEntries.isEmpty ? nil : RowMenu.make(menuEntries)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        context.coordinator.ownsPlayer = player == nil
        view.menu = menuEntries.isEmpty ? nil : RowMenu.make(menuEntries)
        if let player {
            if view.player !== player { view.player = player }
        } else if (view.player?.currentItem?.asset as? AVURLAsset)?.url != file {
            view.player = AVPlayer(url: file)
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        if coordinator.ownsPlayer { view.player?.pause() }
        view.player = nil
    }
}

/// Answers a context click itself. SwiftUI's `contextMenu` never sees one over
/// an `AVPlayerView`, and the Live Text overlay inside it has its own menu.
final class MenuPlayerView: AVPlayerView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        event?.isContextClick == true || super.acceptsFirstMouse(for: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit != nil, menu != nil, let event = NSApp.currentEvent, event.isContextClick else { return hit }
        return self
    }
}
