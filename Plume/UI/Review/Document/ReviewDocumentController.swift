import AppKit
import SwiftUI

/// What the document asks of whoever owns its data.
struct ReviewDocumentActions {
    /// The files near the viewport, nearest first.
    var want: ([String]) -> Void = { _ in }
    var topFileChanged: (String) -> Void = { _ in }
    var toggleCollapsed: (String) -> Void = { _ in }
    var loadAnyway: (String) -> Void = { _ in }
    /// `side` is set when the reader picked one, in the split layout.
    /// `extending` replaces an empty draft the last click left in the file.
    var comment: (_ path: String, _ lines: [DiffLine], _ side: DiffSide?, _ extending: Bool) -> Void = { _, _, _, _ in }
    var commentRoot: (UUID) -> AnyView? = { _ in nil }
    var threadRoot: (String) -> AnyView? = { _ in nil }
    var leadingRoot: () -> AnyView? = { nil }
    var expand: (_ path: String, _ gap: DiffContextExpander.Gap, _ direction: ReviewModel.ExpandDirection) -> Void = { _, _, _ in }
    var moveFile: (Int) -> Void = { _ in }
}

enum ReviewLineHighlight: Equatable {
    /// Under a gutter drag.
    case selecting
    /// Covered by a draft or thread.
    case drafted
}

/// Every changed file as one view-based table: rows recycle, line rows draw
/// with Core Text, and only drafts, threads and the leading row host SwiftUI.
///
/// Rows have fixed heights from the font, except wrapping lines — prose, and
/// every split line — whose heights are measured off the main actor, drafts
/// and threads, which report their own, images, whose heights follow from
/// their pixels and the width, and a file not loaded yet, which reserves its
/// estimate. Any change in height keeps the line at the top of
/// the viewport where it was.
@MainActor
final class ReviewDocumentController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let scrollView = NSScrollView()
    let tableView = ReviewDocumentTableView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("document"))

    var actions = ReviewDocumentActions()
    private(set) lazy var gutter = ReviewGutterInteraction(controller: self)

    private(set) var appearance: ReviewDocumentAppearance
    private(set) var metrics: ReviewDocumentMetrics
    private(set) var segments: [ReviewDocumentSegment] = []
    private(set) var rows: [ReviewDocumentRow] = []
    private var segmentStarts: [String: Int] = [:]
    private var draftedRows = IndexSet()
    private var threadMarks: [Int: Set<DiffSide>] = [:]
    private var uncommentableRows = IndexSet()
    private var imageRows = IndexSet()
    private(set) var selectingRows: ClosedRange<Int>?
    private(set) var selectingSide: DiffSide?
    /// The line row under the pointer, and in a split row, its half.
    private(set) var hover: (row: Int, side: DiffSide?)?
    private var hasLoaded = false
    private var maxColumns = 0

    private var unifiedWraps = ReviewWrapCache()
    private var splitWraps = ReviewWrapCache()
    private var commentHeights: [UUID: CGFloat] = [:]
    private var threadHeights: [String: CGFloat] = [:]
    private var leadingHeight: CGFloat?
    private var threadsNeedingFreshView: Set<String> = []

    private var pendingReveal: PendingReveal?

    private struct PendingReveal {
        let path: String
        let threadID: String?
        let done: () -> Void
        /// A thread's file scrolls into view once, while the thread waits
        /// for the file to load.
        var showedFile = false
    }
    /// Counts as the top file while its header is on screen, since the last
    /// files can't scroll their headers to the top.
    private var revealedPath: String?
    private var lastWanted: [String] = []
    private var lastTop: String?
    private var lastClip: CGRect = .zero
    private var lastImageWidth: CGFloat = 0
    private var isViewportReportScheduled = false

    init(appearance: ReviewDocumentAppearance) {
        self.appearance = appearance
        metrics = ReviewDocumentMetrics(font: appearance.font)
        super.init()
        column.resizingMask = []
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.intercellSpacing = .zero
        tableView.style = .plain
        tableView.selectionHighlightStyle = .none
        tableView.usesAutomaticRowHeights = false
        tableView.gridStyleMask = []
        tableView.focusRingType = .none
        tableView.backgroundColor = appearance.background
        tableView.dataSource = self
        tableView.delegate = self
        tableView.controller = self
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = appearance.background
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipChanged), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(clipChanged), name: NSView.frameDidChangeNotification, object: clip)
        // A scroller appearing as the view widens can leave the clip as wide
        // as it was.
        NotificationCenter.default.addObserver(self, selector: #selector(resizeImages), name: NSView.frameDidChangeNotification, object: scrollView)
    }

    // MARK: Content

    /// Pass `relayout` when the rows changed layout, so no row keeps its
    /// identity: the scroll then stays on the nearest line by number.
    func setSegments(_ new: [ReviewDocumentSegment], relayout: Bool = false) {
        guard hasLoaded else {
            hasLoaded = true
            adopt(new)
            tableView.reloadData()
            didUpdate()
            return
        }
        if relayout {
            let anchor = captureLineAnchor()
            adopt(new)
            tableView.reloadData()
            if let anchor { restore(anchor) }
            didUpdate()
            return
        }
        let changes = ReviewDocumentChanges.between(segments, new)
        guard !changes.isEmpty else {
            adopt(new)
            refreshHighlights()
            return
        }
        preservingAnchor {
            adopt(new)
            tableView.beginUpdates()
            if !changes.removed.isEmpty { tableView.removeRows(at: changes.removed, withAnimation: []) }
            if !changes.inserted.isEmpty { tableView.insertRows(at: changes.inserted, withAnimation: []) }
            tableView.endUpdates()
            if !changes.reloaded.isEmpty {
                let reloaded = changes.reloaded.filteredIndexSet { !updateImageCell(atRow: $0) }
                tableView.reloadData(forRowIndexes: reloaded, columnIndexes: IndexSet(integer: 0))
                tableView.noteHeightOfRows(withIndexesChanged: changes.reloaded)
            }
        }
        didUpdate(changedRows: changes.inserted.union(changes.reloaded))
    }

    /// Reloading a row can swap its cell, which would leave a rewritten image
    /// nothing to fade from.
    private func updateImageCell(atRow row: Int) -> Bool {
        guard case .images(let pair) = rows[row].kind,
              let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ReviewImageCell
        else { return false }
        return cell.update(path: rows[row].path, pair: pair, controller: self)
    }

    func setAppearance(_ new: ReviewDocumentAppearance) {
        guard new != appearance else { return }
        let fontChanged = new.font != appearance.font
        appearance = new
        metrics = ReviewDocumentMetrics(font: new.font)
        tableView.backgroundColor = new.background
        scrollView.backgroundColor = new.background
        if fontChanged {
            unifiedWraps = ReviewWrapCache()
            splitWraps = ReviewWrapCache()
            updateDocumentWidth()
        }
        guard hasLoaded else { return }
        preservingAnchor { tableView.reloadData() }
        if fontChanged { measureWraps() }
    }

    /// Scrolls `path`'s header to the top, once the file is in the document,
    /// or with `threadID`, that thread's row near the top once it has one.
    func reveal(_ path: String, threadID: String? = nil, done: @escaping () -> Void) {
        // The bridge asks again on every model change until the reveal lands.
        let showedFile = pendingReveal.map { $0.path == path && $0.threadID == threadID && $0.showedFile } ?? false
        pendingReveal = PendingReveal(path: path, threadID: threadID, done: done, showedFile: showedFile)
        resolveReveal()
    }

    func setCommentHeight(_ height: CGFloat, for id: UUID) {
        let height = ceil(height)
        guard height > 0, commentHeights[id] != height else { return }
        commentHeights[id] = height
        noteHeight(of: .comment(id))
    }

    func setThreadHeight(_ height: CGFloat, for id: String) {
        let height = ceil(height)
        guard height > 0, threadHeights[id] != height else { return }
        threadHeights[id] = height
        noteHeight(of: .thread(id))
    }

    func setLeadingHeight(_ height: CGFloat) {
        let height = ceil(height)
        guard height > 0, leadingHeight != height else { return }
        leadingHeight = height
        noteHeight(of: .leading)
    }

    /// Hands the thread's row a fresh view, which measures itself again.
    func reloadThread(_ id: String) {
        guard let row = rows.firstIndex(where: { $0.identity == .thread(id) }) else { return }
        threadsNeedingFreshView.insert(id)
        tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
    }

    private func noteHeight(of identity: ReviewDocumentRow.Identity) {
        guard let row = rows.firstIndex(where: { $0.identity == identity }) else { return }
        preservingAnchor { tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row)) }
    }

    func index(of identity: ReviewDocumentRow.Identity, in path: String) -> Int? {
        guard let start = segmentStarts[path] else { return nil }
        var index = start
        while index < rows.count, rows[index].path == path {
            if rows[index].identity == identity { return index }
            index += 1
        }
        return nil
    }

    /// The row under `windowPoint`. A point above or below the document
    /// gives the first or last row, so a drag past either end still lands.
    func row(atWindowPoint windowPoint: NSPoint) -> Int? {
        guard !rows.isEmpty else { return nil }
        let point = tableView.convert(windowPoint, from: nil)
        if point.y < 0 { return 0 }
        let row = tableView.row(at: NSPoint(x: 0, y: point.y))
        return row >= 0 ? row : rows.count - 1
    }

    /// Which half of a split row `windowPoint` is over.
    func side(atWindowPoint windowPoint: NSPoint) -> DiffSide {
        let x = tableView.convert(windowPoint, from: nil).x
        let clip = scrollView.contentView.bounds
        return x < clip.minX + clip.width / 2 ? .old : .new
    }

    func highlight(ofRow row: Int) -> ReviewLineHighlight? {
        if let selectingRows, selectingRows.contains(row) { return .selecting }
        return draftedRows.contains(row) ? .drafted : nil
    }

    func threadSides(ofRow row: Int) -> Set<DiffSide> {
        threadMarks[row] ?? []
    }

    func canComment(onRow row: Int) -> Bool {
        !uncommentableRows.contains(row)
    }

    func setSelectingRows(_ range: ClosedRange<Int>?, side: DiffSide? = nil) {
        guard range != selectingRows || side != selectingSide else { return }
        selectingRows = range
        selectingSide = side
        refreshHighlights()
    }

    /// Moves the hover's `+` to the line row under `windowPoint`, or clears
    /// it for nil.
    func setHover(atWindowPoint windowPoint: NSPoint?) {
        var next: (row: Int, side: DiffSide?)?
        if let windowPoint, !gutter.isDragging {
            let point = tableView.convert(windowPoint, from: nil)
            let row = tableView.row(at: point)
            if rows.indices.contains(row) {
                switch rows[row].kind {
                case _ where !canComment(onRow: row): break
                case .line: next = (row, nil)
                case .splitLine(let split):
                    let side = side(atWindowPoint: windowPoint)
                    if split.line(on: side) != nil { next = (row, side) }
                default: break
                }
            }
        }
        guard next?.row != hover?.row || next?.side != hover?.side else { return }
        let previous = hover?.row
        hover = next
        for row in [previous, next?.row].compactMap({ $0 }) {
            (tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? ReviewDocumentCell)?.redraw()
        }
    }

    func isHovered(row: Int, side: DiffSide?) -> Bool {
        guard let hover else { return false }
        return hover.row == row && hover.side == side
    }

    private func refreshHighlights() {
        tableView.enumerateAvailableRowViews { rowView, row in
            (rowView.view(atColumn: 0) as? ReviewHighlightingCell)?.refreshHighlight(row: row)
        }
    }

    /// How far a point lies above or below the viewport, for a drag to
    /// scroll by.
    func autoscrollDelta(for windowPoint: NSPoint) -> CGFloat {
        let clip = scrollView.contentView
        let y = clip.convert(windowPoint, from: nil).y
        if y < clip.bounds.minY { return y - clip.bounds.minY }
        if y > clip.bounds.maxY { return y - clip.bounds.maxY }
        return 0
    }

    func autoscroll(by delta: CGFloat) {
        guard delta != 0 else { return }
        let step = max(-40, min(40, delta / 2))
        scroll(toY: scrollView.contentView.bounds.minY + step)
    }

    private func adopt(_ new: [ReviewDocumentSegment]) {
        segments = new
        var rows: [ReviewDocumentRow] = []
        rows.reserveCapacity(new.reduce(0) { $0 + $1.rows.count })
        var starts: [String: Int] = [:]
        var drafted = IndexSet()
        var marks: [Int: Set<DiffSide>] = [:]
        var uncommentable = IndexSet()
        var images = IndexSet()
        var columns = 0
        for segment in new {
            starts[segment.path] = rows.count
            for offset in segment.draftedRows { drafted.insert(rows.count + offset) }
            for offset in segment.uncommentableRows { uncommentable.insert(rows.count + offset) }
            for (offset, sides) in segment.threadMarks { marks[rows.count + offset] = sides }
            // A file's image is its only row after the header.
            if case .images = segment.rows.last?.kind { images.insert(rows.count + segment.rows.count - 1) }
            rows.append(contentsOf: segment.rows)
            columns = max(columns, segment.columns)
        }
        self.rows = rows
        segmentStarts = starts
        draftedRows = drafted
        threadMarks = marks
        uncommentableRows = uncommentable
        imageRows = images
        hover = nil
        if columns != maxColumns {
            maxColumns = columns
            updateDocumentWidth()
        }
    }

    /// `changedRows` limits the wrap scan to rows new since the last
    /// update; nil scans every row.
    private func didUpdate(changedRows: IndexSet? = nil) {
        gutter.rowsChanged()
        refreshHighlights()
        measureWraps(changedRows)
        resolveReveal()
        scheduleViewportReport()
    }

    private func resolveReveal() {
        guard var reveal = pendingReveal, let header = segmentStarts[reveal.path] else { return }
        if rows[header].isLeading {
            pendingReveal = nil
            revealedPath = nil
            scroll(toY: 0)
            Task { reveal.done() }
            return
        }
        if let threadID = reveal.threadID {
            guard let row = index(of: .thread(threadID), in: reveal.path) else {
                if !canShowThreads(in: reveal.path) {
                    pendingReveal = nil
                    showFileHeader(header, path: reveal.path)
                    Task { reveal.done() }
                } else if !reveal.showedFile {
                    reveal.showedFile = true
                    pendingReveal = reveal
                    showFileHeader(header, path: reveal.path)
                }
                return
            }
            pendingReveal = nil
            let top = max(tableView.rect(ofRow: row).minY - Self.threadRevealContext, tableView.rect(ofRow: header).minY)
            scroll(toY: top)
            pinThread(threadID, in: reveal.path, offset: top - tableView.rect(ofRow: row).minY)
            revealedPath = reveal.path
            lastTop = reveal.path
            Task { reveal.done() }
            return
        }
        pendingReveal = nil
        showFileHeader(header, path: reveal.path)
        Task { reveal.done() }
    }

    /// False for a folded file or one shown as a placeholder, such as an
    /// over-cap file, whose threads stay hidden until the reader acts.
    private func canShowThreads(in path: String) -> Bool {
        guard let start = segmentStarts[path] else { return false }
        var index = start
        while index < rows.count, rows[index].path == path {
            switch rows[index].kind {
            case .fileHeader(_, collapsed: true, _): return false
            case .placeholder(.pending): return true
            case .placeholder, .images: return false
            default: break
            }
            index += 1
        }
        return true
    }

    /// Space kept above a revealed thread, in points rather than rows,
    /// since the rows above may be other tall threads.
    private static let threadRevealContext: CGFloat = 84

    /// Rows around a revealed thread measure their real height only once
    /// they mount, which moves the thread and can clamp the scroll short of
    /// it, so for a moment the thread rather than the top row holds still.
    private var pinnedThread: (path: String, id: String, offset: CGFloat, until: Date)?

    private func pinThread(_ id: String, in path: String, offset: CGFloat) {
        pinnedThread = (path, id, offset, Date().addingTimeInterval(1))
    }

    private func showFileHeader(_ header: Int, path: String) {
        scroll(toY: tableView.rect(ofRow: header).minY)
        revealedPath = path
        lastTop = path
    }

    // MARK: Anchoring

    private struct Anchor {
        let path: String
        let identity: ReviewDocumentRow.Identity
        let offset: CGFloat
        /// `offset` over the row's height. An image row keeps this instead,
        /// since a change of width or version can leave it far shorter.
        let fraction: CGFloat
        let headerOffset: CGFloat
    }

    private func preservingAnchor(_ update: () -> Void) {
        let anchor = captureAnchor()
        update()
        if let anchor { restore(anchor) }
    }

    private func captureAnchor() -> Anchor? {
        let clip = scrollView.contentView.bounds
        if let pin = pinnedThread {
            if pin.until > Date(), index(of: .thread(pin.id), in: pin.path) != nil, let header = segmentStarts[pin.path] {
                return Anchor(
                    path: pin.path, identity: .thread(pin.id), offset: pin.offset, fraction: 0,
                    headerOffset: clip.minY - tableView.rect(ofRow: header).minY
                )
            }
            pinnedThread = nil
        }
        guard clip.minY > 0 else { return nil }
        let row = tableView.row(at: NSPoint(x: clip.minX, y: clip.minY))
        guard rows.indices.contains(row), let header = segmentStarts[rows[row].path] else { return nil }
        let rect = tableView.rect(ofRow: row)
        return Anchor(
            path: rows[row].path,
            identity: rows[row].identity,
            offset: clip.minY - rect.minY,
            fraction: min(max((clip.minY - rect.minY) / max(rect.height, 1), 0), 1),
            headerOffset: clip.minY - tableView.rect(ofRow: header).minY
        )
    }

    private func restore(_ anchor: Anchor) {
        let y: CGFloat
        // An image takes over the place in the placeholder it replaces.
        let image = switch anchor.identity {
        case .images, .placeholder: index(of: .images(anchor.path), in: anchor.path)
        default: Int?.none
        }
        if let image {
            let rect = tableView.rect(ofRow: image)
            y = rect.minY + rect.height * anchor.fraction
        } else if let row = index(of: anchor.identity, in: anchor.path) {
            y = tableView.rect(ofRow: row).minY + anchor.offset
        } else if let header = segmentStarts[anchor.path] {
            y = tableView.rect(ofRow: header).minY + anchor.headerOffset
        } else {
            return
        }
        scroll(toY: y)
    }

    private struct LineAnchor {
        let path: String
        let old: Int?
        let new: Int?
        let headerOffset: CGFloat
    }

    /// The first line row at or below the top of the viewport, by its numbers.
    private func captureLineAnchor() -> LineAnchor? {
        let clip = scrollView.contentView.bounds
        guard clip.minY > 0 else { return nil }
        let top = tableView.row(at: NSPoint(x: clip.minX, y: clip.minY))
        guard rows.indices.contains(top), let header = segmentStarts[rows[top].path] else { return nil }
        let path = rows[top].path
        var index = top
        while index < rows.count, rows[index].path == path, rows[index].numbers == nil { index += 1 }
        let numbers = index < rows.count && rows[index].path == path ? rows[index].numbers : nil
        return LineAnchor(
            path: path,
            old: numbers?.old,
            new: numbers?.new,
            headerOffset: clip.minY - tableView.rect(ofRow: header).minY
        )
    }

    private func restore(_ anchor: LineAnchor) {
        guard let start = segmentStarts[anchor.path] else { return }
        var index = start
        var match: Int?
        while index < rows.count, rows[index].path == anchor.path {
            if let numbers = rows[index].numbers {
                let sameNew = anchor.new != nil && numbers.new == anchor.new
                let sameOld = anchor.old != nil && numbers.old == anchor.old
                if sameNew || sameOld {
                    match = index
                    break
                }
                if match == nil, let new = anchor.new, let rowNew = numbers.new, rowNew > new { match = index }
            }
            index += 1
        }
        if let match {
            scroll(toY: tableView.rect(ofRow: match).minY)
        } else {
            scroll(toY: tableView.rect(ofRow: start).minY + anchor.headerOffset)
        }
    }

    private func scroll(toY y: CGFloat) {
        let clip = scrollView.contentView
        let maxY = max(tableView.frame.height - clip.bounds.height, 0)
        let target = min(max(y, 0), maxY)
        guard target != clip.bounds.minY else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: target))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Viewport

    @objc private func clipChanged() {
        let clip = scrollView.contentView.bounds
        let widthChanged = clip.width != lastClip.width
        let xChanged = clip.minX != lastClip.minX
        lastClip = clip
        if widthChanged {
            updateDocumentWidth()
            resizeImages()
            measureWraps()
        }
        if widthChanged || xChanged { pinVisibleCells() }
        scheduleViewportReport()
    }

    /// The width an image row lays out in. It always leaves room for a
    /// scroller that takes space: were a row to shrink when one appears, the
    /// document could then fit without it, and the scroller would hide again.
    var imageWidth: CGFloat {
        max(scrollView.frame.width - NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy), 1)
    }

    @objc private func resizeImages() {
        guard imageWidth != lastImageWidth else { return }
        lastImageWidth = imageWidth
        guard !imageRows.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            preservingAnchor { tableView.noteHeightOfRows(withIndexesChanged: imageRows) }
        }
        tableView.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? ReviewImageCell else { return }
            cell.needsLayout = true
            cell.redraw()
        }
    }

    private func pinVisibleCells() {
        let clip = scrollView.contentView.bounds
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? ReviewDocumentCell)?.pin(x: clip.minX, width: clip.width)
        }
    }

    private func updateDocumentWidth() {
        let clipWidth = scrollView.contentView.bounds.width
        let width = max(clipWidth, maxColumns > 0 ? metrics.codeWidth(columns: maxColumns) : 0)
        guard column.width != width else { return }
        column.width = width
    }

    /// Reports after the current update, so a report never writes to the
    /// model from inside a SwiftUI update.
    private func scheduleViewportReport() {
        guard !isViewportReportScheduled else { return }
        isViewportReportScheduled = true
        Task { [weak self] in
            guard let self else { return }
            isViewportReportScheduled = false
            reportViewport()
        }
    }

    private func reportViewport() {
        guard !rows.isEmpty else { return }
        let visible = scrollView.contentView.bounds
        let shown = tableView.rows(in: visible)
        let near = tableView.rows(in: visible.insetBy(dx: 0, dy: -visible.height))
        var paths: [String] = []
        var seen = Set<String>()
        func add(_ range: some Sequence<Int>) {
            for row in range where rows.indices.contains(row) && !rows[row].isLeading && seen.insert(rows[row].path).inserted {
                paths.append(rows[row].path)
            }
        }
        add(shown.location ..< NSMaxRange(shown))
        add(NSMaxRange(shown) ..< NSMaxRange(near))
        add((near.location ..< shown.location).reversed())
        if paths != lastWanted {
            lastWanted = paths
            actions.want(paths)
        }

        var topRow = tableView.row(at: NSPoint(x: visible.minX, y: visible.minY))
        if rows.indices.contains(topRow), rows[topRow].isLeading { topRow += 1 }
        guard rows.indices.contains(topRow) else { return }
        var top = rows[topRow].path
        if let revealedPath {
            if let header = segmentStarts[revealedPath], tableView.rect(ofRow: header).intersects(visible) {
                top = revealedPath
            } else {
                self.revealedPath = nil
            }
        }
        if top != lastTop {
            lastTop = top
            actions.topFileChanged(top)
        }
    }

    // MARK: Wrapping

    private var unifiedTextWidth: CGFloat {
        scrollView.contentView.bounds.width - ReviewDocumentMetrics.gutterWidth - ReviewDocumentMetrics.textInset - 8
    }

    /// The text width in each half of a split row.
    var splitTextWidth: CGFloat {
        floor(scrollView.contentView.bounds.width / 2) - ReviewDocumentMetrics.splitGutterWidth - ReviewDocumentMetrics.textInset - 8
    }

    /// Measures wrapping lines off the main actor: every one when the width
    /// changed, else only those not measured yet. A line that cannot reach
    /// the width at one column per UTF-8 byte is one line high unmeasured.
    private func measureWraps(_ changedRows: IndexSet? = nil) {
        measure(\.unifiedWraps, width: unifiedTextWidth, rows: changedRows) { row in
            if case .line(let line, _, true) = row.kind { return [line.text] }
            return []
        }
        measure(\.splitWraps, width: splitTextWidth, rows: changedRows) { row in
            guard case .splitLine(let split) = row.kind else { return [] }
            return [split.left?.text, split.right?.text].compactMap { $0 }
        }
    }

    private func measure(
        _ cache: ReferenceWritableKeyPath<ReviewDocumentController, ReviewWrapCache>,
        width: CGFloat,
        rows changedRows: IndexSet?,
        texts: (ReviewDocumentRow) -> [String]
    ) {
        guard width > 0 else { return }
        let current = self[keyPath: cache]
        let remeasures = width != current.width
        let maxColumns = Int(width / metrics.characterWidth)
        var wanted: [String] = []
        var seen = Set<String>()
        let scanned: [Int] = if !remeasures, let changedRows {
            changedRows.filter { rows.indices.contains($0) }
        } else {
            Array(rows.indices)
        }
        for index in scanned {
            for text in texts(rows[index]) where ReviewWrapCache.mightWrap(text, columns: maxColumns) {
                if (remeasures || current.heights[text] == nil), seen.insert(text).inserted { wanted.append(text) }
            }
        }
        guard !wanted.isEmpty else {
            if remeasures { self[keyPath: cache] = ReviewWrapCache(width: width) }
            return
        }
        let font = appearance.font
        let fontName = font.fontName
        let fontSize = font.pointSize
        let tabInterval = metrics.characterWidth * CGFloat(ReviewDocument.tabWidth)
        let lineHeight = metrics.lineHeight
        let measured = wanted
        Task { [weak self] in
            let heights = await Task.detached(priority: .userInitiated) {
                ReviewWrapMeasure.heights(
                    of: measured, fontName: fontName, fontSize: fontSize,
                    tabInterval: tabInterval, width: width, lineHeight: lineHeight
                )
            }.value
            self?.apply(heights, to: cache, width: width, fontName: fontName, fontSize: fontSize)
        }
    }

    private func apply(
        _ heights: [String: CGFloat],
        to cache: ReferenceWritableKeyPath<ReviewDocumentController, ReviewWrapCache>,
        width: CGFloat,
        fontName: String,
        fontSize: CGFloat
    ) {
        let currentWidth = cache == \.splitWraps ? splitTextWidth : unifiedTextWidth
        guard width == currentWidth, fontName == appearance.font.fontName, fontSize == appearance.font.pointSize else { return }
        if width == self[keyPath: cache].width {
            self[keyPath: cache].heights.merge(heights) { _, new in new }
        } else {
            self[keyPath: cache] = ReviewWrapCache(width: width, heights: heights)
        }
        var changed = IndexSet()
        for (index, row) in rows.enumerated() {
            switch row.kind {
            case .line(let line, _, true) where cache == \.unifiedWraps:
                if heights[line.text] != nil { changed.insert(index) }
            case .splitLine(let split) where cache == \.splitWraps:
                if [split.left?.text, split.right?.text].contains(where: { $0.map { heights[$0] != nil } ?? false }) {
                    changed.insert(index)
                }
            default:
                break
            }
        }
        guard !changed.isEmpty else { return }
        preservingAnchor { tableView.noteHeightOfRows(withIndexesChanged: changed) }
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? ReviewDocumentCell)?.redraw()
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row].kind {
        case .fileHeader: ReviewDocumentMetrics.headerHeight
        case .hunk: metrics.lineHeight + 6
        case .expander: metrics.lineHeight + 10
        case .line(let line, _, let wraps): wraps ? unifiedWraps.height(of: line.text, lineHeight: metrics.lineHeight) : metrics.lineHeight
        case .splitLine(let split):
            max(
                split.left.map { splitWraps.height(of: $0.text, lineHeight: metrics.lineHeight) } ?? metrics.lineHeight,
                split.right.map { splitWraps.height(of: $0.text, lineHeight: metrics.lineHeight) } ?? metrics.lineHeight
            )
        case .placeholder(.pending(let estimatedRows)):
            max(CGFloat(estimatedRows) * metrics.lineHeight, ReviewDocumentMetrics.messageHeight)
        case .placeholder(.tooLarge): ReviewPlaceholderCell.tooLargeHeight
        case .placeholder: ReviewDocumentMetrics.messageHeight
        case .images(let pair):
            ReviewImageLayout(pair, width: imageWidth, captionHeight: metrics.lineHeight).height
        case .comment(let id): commentHeights[id] ?? ReviewDocumentMetrics.defaultCommentHeight
        case .thread(let id): threadHeights[id] ?? ReviewDocumentMetrics.defaultCommentHeight
        case .leading: leadingHeight ?? ReviewDocumentMetrics.defaultCommentHeight
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = rows[row]
        let cell: ReviewDocumentCell
        switch item.kind {
        case .line(let line, let spans, let wraps):
            let lineCell = reuse(ReviewLineCell.reuseIdentifier, ReviewLineCell.init)
            lineCell.configure(path: item.path, line: line, spans: spans, wraps: wraps, commentable: canComment(onRow: row), controller: self)
            cell = lineCell
        case .splitLine(let split):
            let splitCell = reuse(ReviewSplitLineCell.reuseIdentifier, ReviewSplitLineCell.init)
            splitCell.configure(path: item.path, split: split, commentable: canComment(onRow: row), controller: self)
            cell = splitCell
        case .hunk(let header):
            let hunkCell = reuse(ReviewHunkCell.reuseIdentifier, ReviewHunkCell.init)
            hunkCell.configure(header: header, controller: self)
            cell = hunkCell
        case .expander(let gap):
            let expanderCell = reuse(ReviewExpanderCell.reuseIdentifier, ReviewExpanderCell.init)
            expanderCell.configure(path: item.path, gap: gap, controller: self)
            cell = expanderCell
        case .fileHeader(let file, let collapsed, let comments):
            let headerCell = reuse(ReviewFileHeaderCell.reuseIdentifier, ReviewFileHeaderCell.init)
            headerCell.configure(file: file, collapsed: collapsed, comments: comments, controller: self)
            cell = headerCell
        case .placeholder(let placeholder):
            let placeholderCell = reuse(ReviewPlaceholderCell.reuseIdentifier, ReviewPlaceholderCell.init)
            placeholderCell.configure(path: item.path, placeholder: placeholder, controller: self)
            cell = placeholderCell
        case .images(let pair):
            let imageCell = reuse(ReviewImageCell.reuseIdentifier, ReviewImageCell.init)
            imageCell.configure(path: item.path, pair: pair, controller: self)
            cell = imageCell
        case .comment(let id):
            let commentCell = reuse(ReviewHostingCell.commentIdentifier) { ReviewHostingCell(identifier: ReviewHostingCell.commentIdentifier) }
            if let root = actions.commentRoot(id) {
                commentCell.configure(key: id.uuidString, root: root, controller: self)
            }
            cell = commentCell
        case .thread(let id):
            let threadCell = reuse(ReviewHostingCell.threadIdentifier) { ReviewHostingCell(identifier: ReviewHostingCell.threadIdentifier) }
            let fresh = threadsNeedingFreshView.remove(id) != nil
            threadCell.configure(key: id, root: actions.threadRoot(id) ?? AnyView(EmptyView()), controller: self, force: fresh)
            cell = threadCell
        case .leading:
            let leadingCell = reuse(ReviewHostingCell.leadingIdentifier) { ReviewHostingCell(identifier: ReviewHostingCell.leadingIdentifier) }
            leadingCell.configure(key: "leading", root: actions.leadingRoot() ?? AnyView(EmptyView()), controller: self)
            cell = leadingCell
        }
        let clip = scrollView.contentView.bounds
        cell.pin(x: clip.minX, width: clip.width)
        return cell
    }

    private func reuse<Cell: ReviewDocumentCell>(_ identifier: NSUserInterfaceItemIdentifier, _ make: () -> Cell) -> Cell {
        tableView.makeView(withIdentifier: identifier, owner: nil) as? Cell ?? make()
    }
}

/// Wrapped heights by text, valid at `width`.
struct ReviewWrapCache {
    var width: CGFloat = 0
    var heights: [String: CGFloat] = [:]

    func height(of text: String, lineHeight: CGFloat) -> CGFloat {
        heights[text] ?? lineHeight
    }

    /// Whether `text` could take more than `columns` columns: a tab takes up
    /// to `tabWidth`, and nothing takes more columns than its UTF-8 bytes.
    static func mightWrap(_ text: String, columns: Int) -> Bool {
        var count = 0
        for byte in text.utf8 {
            count += byte == 0x09 ? ReviewDocument.tabWidth : 1
            if count > columns { return true }
        }
        return false
    }
}

/// Gutter presses, in rows. A press drafts a comment on its line, and a
/// drag drafts one on every line it covers, within the file it started in.
/// A shift-press starts from where the last comment started instead, so a
/// shift-click extends that comment to this line. In a split row the half
/// pressed picks the side.
///
/// The drag follows window events through a local monitor rather than the
/// gutter view, because the view it started in can scroll away and be
/// reused mid-drag.
@MainActor
final class ReviewGutterInteraction {
    private unowned let controller: ReviewDocumentController
    private var anchor: (path: String, identity: ReviewDocumentRow.Identity, side: DiffSide?)?
    private var drag: Drag?
    private var monitor: Any?
    private var autoscrollTimer: Timer?

    private struct Drag {
        let path: String
        let start: ReviewDocumentRow.Identity
        let side: DiffSide?
        let extending: Bool
        var point: NSPoint
    }

    init(controller: ReviewDocumentController) {
        self.controller = controller
    }

    var isDragging: Bool { drag != nil }

    func mouseDown(row: Int, side: DiffSide? = nil, event: NSEvent) {
        guard begin(row: row, side: side, extending: event.modifierFlags.contains(.shift), at: event.locationInWindow) else { return }
        controller.setHover(atWindowPoint: nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self else { return event }
            return handle(event)
        }
    }

    /// A press and release on `row`, as a click without a pointer.
    func click(row: Int, side: DiffSide? = nil, extending: Bool) {
        let point = controller.tableView.convert(NSPoint(x: 0, y: controller.tableView.rect(ofRow: row).midY), to: nil)
        guard begin(row: row, side: side, extending: extending, at: point) else { return }
        finish()
    }

    /// Re-resolves the drag's rows after the document changes under it.
    func rowsChanged() {
        if drag != nil { update() }
    }

    private func begin(row: Int, side: DiffSide?, extending: Bool, at point: NSPoint) -> Bool {
        cancel()
        let rows = controller.rows
        guard rows.indices.contains(row), rows[row].line(on: side) != nil, controller.canComment(onRow: row) else { return false }
        let path = rows[row].path
        var start = rows[row].identity
        var extends = false
        if extending, let anchor, anchor.path == path, anchor.side == side, controller.index(of: anchor.identity, in: path) != nil {
            start = anchor.identity
            extends = true
        }
        drag = Drag(path: path, start: start, side: side, extending: extends, point: point)
        update()
        return true
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard drag != nil else { return event }
        switch event.type {
        case .leftMouseDragged:
            drag?.point = event.locationInWindow
            update()
            updateAutoscroll()
            return nil
        case .leftMouseUp:
            drag?.point = event.locationInWindow
            update()
            finish()
            return nil
        case .keyDown where event.keyCode == 53:
            cancel()
            return nil
        default:
            return event
        }
    }

    private var selection: (path: String, rows: ClosedRange<Int>)? {
        guard let drag,
              let start = controller.index(of: drag.start, in: drag.path),
              let current = controller.row(atWindowPoint: drag.point),
              let rows = ReviewLineSelection.rows(
                  from: start, to: current, in: controller.rows, side: drag.side,
                  isBlocked: { [controller] in !controller.canComment(onRow: $0) }
              )
        else { return nil }
        return (drag.path, rows)
    }

    private func update() {
        guard let drag else { return }
        guard let selection else { return cancel() }
        controller.setSelectingRows(selection.rows, side: drag.side)
    }

    private func finish() {
        guard let drag, let selection else { return cancel() }
        let lines = ReviewLineSelection.lines(in: selection.rows, of: controller.rows, side: drag.side)
        anchor = (drag.path, drag.start, drag.side)
        end()
        controller.actions.comment(drag.path, lines, drag.side, drag.extending)
    }

    private func cancel() {
        guard drag != nil else { return }
        end()
    }

    private func end() {
        drag = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
        controller.setSelectingRows(nil)
    }

    private func updateAutoscroll() {
        guard let drag, controller.autoscrollDelta(for: drag.point) != 0 else {
            autoscrollTimer?.invalidate()
            autoscrollTimer = nil
            return
        }
        guard autoscrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoscroll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoscrollTimer = timer
    }

    private func autoscroll() {
        guard let drag else { return }
        controller.autoscroll(by: controller.autoscrollDelta(for: drag.point))
        update()
        updateAutoscroll()
    }
}

final class ReviewDocumentTableView: NSTableView {
    weak var controller: ReviewDocumentController?
    private var hoverArea: NSTrackingArea?

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            return super.keyDown(with: event)
        }
        let offset: Int? = switch (event.charactersIgnoringModifiers, event.keyCode) {
        case ("j", _), (_, 125): 1
        case ("k", _), (_, 126): -1
        default: nil
        }
        if let offset {
            controller?.actions.moveFile(offset)
        } else {
            super.keyDown(with: event)
        }
    }

    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        controller?.setHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        controller?.setHover(atWindowPoint: nil)
    }

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        if controller?.hover != nil, let window {
            controller?.setHover(atWindowPoint: window.mouseLocationOutsideOfEventStream)
        }
    }
}
