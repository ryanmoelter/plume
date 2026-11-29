import AppKit
import SwiftUI

/// The review's diff: every changed file in one scrolling document. A host
/// embeds it with a model from `ReviewStore`, for the working tree or any
/// fixed range.
struct ReviewDocumentView: NSViewRepresentable {
    let model: ReviewModel

    func makeCoordinator() -> ReviewDocumentBridge {
        ReviewDocumentBridge(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.start(appearance: Self.appearance(in: context.environment))
        return context.coordinator.controller.scrollView
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.controller.setAppearance(Self.appearance(in: context.environment))
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ReviewDocumentBridge) {
        coordinator.stop()
    }

    static func appearance(in environment: EnvironmentValues) -> ReviewDocumentAppearance {
        let theme = environment.theme
        let size = theme.typography.bodySize * AppSettings.shared.codeFontSizeMultiplier
        let font = Font.chatCode(size: size).resolve(in: environment.fontResolutionContext).ctFont as NSFont
        return ReviewDocumentAppearance(palette: theme.colors, font: font)
    }
}

/// Feeds the model's files to the document as segments, rebuilding only the
/// files whose rows changed.
@MainActor
final class ReviewDocumentBridge {
    private let model: ReviewModel
    private(set) var controller: ReviewDocumentController!
    private var cache: [String: Cached] = [:]
    private var isActive = false
    private var layout: ReviewDiffLayout?
    private var threadRevisions: [String: Int] = [:]

    private struct Cached {
        let key: Key
        let segment: ReviewDocumentSegment
    }

    private struct Key: Equatable {
        let file: DiffFileSummary
        let collapsed: Bool
        let state: State
        let layout: ReviewDiffLayout
        let comments: [Anchor]
        let threads: [ReviewInlineThread]
        let expansions: [Int: DiffContextExpander.Expansion]
        let newSideLines: Int?
        let contextLines: Int
        let commentsStayInDiff: Bool
    }

    private enum State: Equatable {
        case pending
        case failed(String)
        case loaded(version: Int)

        init(_ state: ReviewContentState?) {
            switch state {
            case nil, .loading: self = .pending
            case .failed(let message): self = .failed(message)
            case .loaded(_, let version): self = .loaded(version: version)
            }
        }
    }

    private struct Anchor: Equatable {
        let id: UUID
        let side: ReviewComment.Side
        let lines: ClosedRange<Int>
        /// The header counts saved drafts, so saving one rebuilds the segment.
        let isSaved: Bool
    }

    init(model: ReviewModel) {
        self.model = model
    }

    func start(appearance: ReviewDocumentAppearance) {
        let controller = ReviewDocumentController(appearance: appearance)
        self.controller = controller
        let model = model
        controller.actions = ReviewDocumentActions(
            want: { model.want($0) },
            topFileChanged: { model.noteTopFile($0) },
            toggleCollapsed: { model.toggleCollapsed($0) },
            loadAnyway: { model.loadContent(for: $0, liftingCap: true) },
            comment: { path, lines, side, extending in
                if extending, let previous = model.placedComments.last, previous.path == path, previous.body.isEmpty {
                    model.deleteComment(previous.id)
                }
                model.addComment(path: path, lines: lines, side: side)
            },
            commentRoot: { [weak controller] id in
                guard model.comments.contains(where: { $0.id == id }) else { return nil }
                return AnyView(ReviewMeasuredRow {
                    ReviewCommentEditor(model: model, id: id)
                } onHeight: { height in
                    controller?.setCommentHeight(height, for: id)
                })
            },
            threadRoot: { [weak controller] id in
                guard let content = model.threadContent else { return nil }
                return AnyView(ReviewMeasuredRow {
                    content(id).plumeID(AccessibilityID.reviewThread, label: id)
                } onHeight: { height in
                    controller?.setThreadHeight(height, for: id)
                })
            },
            leadingRoot: { [weak controller] in
                guard let content = model.leadingContent else { return nil }
                return AnyView(ReviewMeasuredRow {
                    content()
                } onHeight: { height in
                    controller?.setLeadingHeight(height)
                })
            },
            expand: { model.expand($0, gap: $1, $2) },
            moveFile: { model.selectFile(offset: $0) }
        )
        isActive = true
        observe()
    }

    func stop() {
        isActive = false
    }

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func apply() {
        let layout = AppSettings.shared.reviewDiffLayout
        let comments = Dictionary(grouping: model.placedComments, by: \.path)
        let threads = model.threadContent == nil ? [:] : Dictionary(grouping: model.inlineThreads, by: \.path)
        let collapsed = model.collapsedPaths
        let contents = model.contents
        let expansions = model.expansions
        let contextSpans = model.contextSpans
        let newSides = model.newSides
        var segments: [ReviewDocumentSegment] = []
        segments.reserveCapacity(model.files.count + 1)
        if model.leadingContent != nil {
            segments.append(ReviewDocumentSegment(path: ReviewDocumentRow.leading.path, rows: [.leading], columns: 0))
        }
        var next: [String: Cached] = [:]
        for file in model.files {
            let drafts = comments[file.path] ?? []
            let fileThreads = threads[file.path] ?? []
            let spans = contextSpans[file.path] ?? [:]
            let newSide = newSides[file.path]
            var state = contents[file.path]
            if let newSide, case .loaded(.text(let body), let version) = state {
                state = .loaded(.text(body.withNewLines(newSide)), version: version)
            }
            let key = Key(
                file: file,
                collapsed: collapsed.contains(file.path),
                state: State(state),
                layout: layout,
                comments: drafts.map {
                    Anchor(
                        id: $0.id, side: $0.side, lines: $0.lines,
                        isSaved: !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                },
                threads: fileThreads,
                expansions: expansions[file.path] ?? [:],
                newSideLines: newSide?.count,
                contextLines: spans.count,
                commentsStayInDiff: model.commentsStayInDiff
            )
            let cached = cache[file.path].flatMap { $0.key == key ? $0 : nil } ?? Cached(
                key: key,
                segment: ReviewDocument.segment(
                    file: file, state: state, collapsed: key.collapsed, comments: drafts,
                    threads: fileThreads, layout: layout, expansions: key.expansions, contextSpans: spans,
                    commentsStayInDiff: key.commentsStayInDiff
                )
            )
            next[file.path] = cached
            segments.append(cached.segment)
        }
        cache = next
        let relayout = self.layout != nil && self.layout != layout
        self.layout = layout
        controller.setSegments(segments, relayout: relayout)
        let revisions = model.threadHeightRevisions
        for (id, revision) in revisions where threadRevisions[id] != revision {
            controller.reloadThread(id)
        }
        threadRevisions = revisions
        if let request = model.revealRequest {
            controller.reveal(request.path, threadID: request.threadID) { [weak model] in model?.consumeReveal(request) }
        }
    }
}

/// A draft or thread in the document, top-aligned in its row, reporting its
/// height.
private struct ReviewMeasuredRow<Content: View>: View {
    @ViewBuilder let content: Content
    let onHeight: (CGFloat) -> Void

    var body: some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                Task { onHeight(height) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .plumeTheme(bodySize: CGFloat(AppSettings.defaultChatFontSize), setsAmbientFont: false)
    }
}
