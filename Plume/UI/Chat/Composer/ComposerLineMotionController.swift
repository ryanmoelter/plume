import AppKit
import QuartzCore

/// Slides the paragraphs of the composer or a markdown tab from where they
/// were to where an edit put them, and fades and stretches the decorations
/// it changed.
///
/// The text view always holds its final layout. TextKit 2 gives each
/// paragraph a view of its own, and this adds an animation to that view's
/// layer that starts at the old position and ends at none. So an edit never
/// waits for a slide, and typing into a sliding line shows in it at once.
///
/// TextKit replaces a paragraph's view whenever it lays the paragraph out
/// again. `textViewDidLayout()` then puts the same animation, with the same
/// start time, on the new view.
@MainActor
final class ComposerLineMotionController {
    private weak var textView: MarkdownTextView?

    init(textView: MarkdownTextView) {
        self.textView = textView
    }

    private static let spring = CASpringAnimation(
        perceptualDuration: ComposerHeightMotion.slideDuration * SwitchTransitionStyle.slowFactor,
        bounce: ComposerHeightMotion.slideBounce
    )

    /// Whether an eased frame around the composer cuts off what draws past it.
    var hasEasedEdge: () -> Bool = { false }
    /// Whether the text needs another height than the composer has.
    var needsNewHeight: () -> Bool = { false }

    /// Ends the slides. Fires on the main queue.
    var scheduler: any TimeoutScheduler = DispatchTimeoutScheduler(queue: .main)
    #if DEBUG
    /// Replaces the system's Reduce Motion setting and Plume's own.
    var reducesMotionOverride: Bool?
    /// Replaces the duration, for tests that act mid-slide.
    var durationOverride: CFTimeInterval?
    #endif

    private var reducesMotion: Bool {
        #if DEBUG
        if let reducesMotionOverride { return reducesMotionOverride }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !AppSettings.shared.animateTypedText
    }

    private var isEnabled: Bool {
        guard let textView else { return false }
        return textView.markdownMetrics != nil && textView.window != nil && !textView.hasMarkedText()
            && !reducesMotion
    }

    struct Slide: Equatable {
        var id: Int
        /// Where it starts, from the paragraph's place in the layout.
        var offset: CGSize
        var startTime: CFTimeInterval
        var duration: CFTimeInterval

        /// Names the offset too, because the caret and the backdrops move
        /// from one line's slide to another's.
        fileprivate var key: String { "composer-slide-\(id)-\(Int(offset.width.rounded()))-\(Int(offset.height.rounded()))-\(Int(startTime * 1000))" }

        /// Columns differ by a rounding error from one line to the next.
        func isAlike(_ other: Slide) -> Bool {
            id == other.id && abs(offset.width - other.offset.width) < 0.5 && abs(offset.height - other.offset.height) < 0.5
        }
    }

    /// The edit an animation belongs to. Its animations start and end together.
    private struct Timing {
        var id: Int
        var startTime: CFTimeInterval
        var duration: CFTimeInterval
    }

    /// A bullet, checkbox or rule fading in, over the one it replaces.
    private struct MarkFade {
        var timing: Timing
        var old: ComposerLineMotion.Mark?
    }

    /// A code box or quote bar fading in, or stretching from its old shape.
    private struct BlockMotion {
        struct Stretch {
            var timing: Timing
            var origin: CGSize
            var size: CGSize

            var key: String {
                let lengths = [origin.width, origin.height, size.width, size.height].map { String(Int($0.rounded())) }
                return "\(timing.id)-\(Int(timing.startTime * 1000))-" + lengths.joined(separator: "-")
            }
        }

        var kind: ComposerLineMotion.Block.Kind
        /// Where its first line starts, and its left end: what tells it from
        /// the other blocks of the current layout.
        var start: Int
        var minX: CGFloat
        var fadeIn: Timing?
        var stretches: [Stretch] = []

        func matches(_ block: ComposerLineMotion.Block) -> Bool {
            block.kind == kind && block.start == start && abs(block.rect.minX - minX) < 0.5
        }
    }

    private struct Snapshot {
        var layout: ComposerLineMotion.Layout
        /// Each line's layout, spacing included.
        var bands: [Int: CGRect]
        /// Each paragraph's own layout, top to bottom, by where it starts.
        var fragments: [(start: Int, band: CGRect)]
        var decorations: ComposerDecorations.Decorations
        var blocks: [ComposerLineMotion.Block]

        func band(at start: Int) -> CGRect? {
            firstFragment { $0.start >= start }.flatMap { $0.start == start ? $0.band : nil }
        }

        func start(at y: CGFloat) -> Int? {
            firstFragment { $0.band.maxY > y }.flatMap { $0.band.minY <= y ? $0.start : nil }
        }

        /// The first fragment for which `isPast` holds, as it does for all after it.
        private func firstFragment(where isPast: ((start: Int, band: CGRect)) -> Bool) -> (start: Int, band: CGRect)? {
            var (low, high) = (0, fragments.count)
            while low < high {
                let middle = (low + high) / 2
                if isPast(fragments[middle]) { high = middle } else { low = middle + 1 }
            }
            return low < fragments.count ? fragments[low] : nil
        }

        /// Whether `line` was near enough to the visible lines to be read.
        func hasRead(_ line: Int) -> Bool { bands[line] != nil }

        func marks(ofLine line: Int) -> ComposerDecorations.Decorations? {
            bands[line].map(decorations.marks(in:))
        }
    }

    private struct Before {
        var snapshot: Snapshot
        /// What was running on each line.
        var slides: [Int: [Slide]]
        var markFades: [Int: MarkFade]
        var textFades: [Int: Timing]
        var blocks: [BlockMotion?]
        var visibleTop: CGFloat
        var editStart: Int?
        /// What the edit has replaced so far, in the text as it is now.
        var edited: NSRange?
        /// Whether it changed the text in places further apart than a line
        /// break, as closing a new code block doesn't.
        var isScattered = false

        mutating func addEdit(_ edit: ComposerChipTransition.Edit) {
            let change = edit.replacementLength - edit.range.length
            guard let edited else {
                edited = NSRange(location: edit.range.location, length: edit.replacementLength)
                return
            }
            if edit.range.location > NSMaxRange(edited) + 1 || NSMaxRange(edit.range) + 1 < edited.location { isScattered = true }
            let start = min(edited.location, edit.range.location)
            self.edited = NSRange(location: start, length: max(NSMaxRange(edited), NSMaxRange(edit.range)) + change - start)
        }
    }

    /// The slides running on each paragraph, by where it starts in the text.
    /// An edit during a slide adds another, and the two add up.
    private(set) var slides: [Int: [Slide]] = [:]
    private var markFades: [Int: MarkFade] = [:]
    /// The text of lines the edit added, fading in while the lines it lands
    /// on slide away. An empty line has none, so typing in it shows at once.
    private var textFades: [Int: Timing] = [:]
    private var blockMotions: [BlockMotion] = []
    /// What the edit removed, fading out where it was.
    private var ghosts: [(timing: Timing, view: NSView)] = []

    private var before: Before?
    private var nextID = 0
    private var backdrops: [ComposerLineBackdrop] = []
    private var markViews: [Int: (new: ComposerDecorationView, old: ComposerDecorationView?)] = [:]
    private var blockViews: [ComposerBlockView] = []

    var isRunning: Bool { !slides.isEmpty || !markFades.isEmpty || !textFades.isEmpty || !blockMotions.isEmpty || !ghosts.isEmpty }

    /// Where the sliding paragraphs are laid out. Their decorations draw in
    /// views that slide with them, not in the text view.
    private(set) var bands: [CGRect] = []
    /// Where marks are fading, and the blocks that are moving.
    private var fadeBands: [CGRect] = []
    private var movingBlocks: [CGRect] = []

    /// What the text view draws itself.
    func still(_ decorations: ComposerDecorations.Decorations) -> ComposerDecorations.Decorations {
        guard isRunning else { return decorations }
        var result = decorations.still(outside: bands).withoutMarks(in: fadeBands)
        result.codeBoxes.removeAll(where: isMoving)
        result.quoteBars.removeAll(where: isMoving)
        return result
    }

    func withoutFadingMarks(_ decorations: ComposerDecorations.Decorations) -> ComposerDecorations.Decorations {
        decorations.withoutMarks(in: fadeBands)
    }

    private func isMoving(_ block: CGRect) -> Bool {
        movingBlocks.contains { abs($0.minX - block.minX) < 0.5 && abs($0.minY - block.minY) < 0.5 && $0.width == block.width }
    }

    // MARK: Hooks

    /// Called before an edit that may move lines reaches the text storage.
    func prepare() {
        if isGrouping, before != nil { return }
        before = nil
        guard isEnabled, let textView, let snapshot = readSnapshot() else { return }
        func byLine<Motion>(_ running: [Int: Motion]) -> [Int: Motion] {
            let pairs = snapshot.layout.paragraphs.compactMap { paragraph in running[paragraph.start].map { (paragraph.line, $0) } }
            return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        }
        let blocks = snapshot.blocks.map { block in blockMotions.first { $0.matches(block) } }
        before = Before(
            snapshot: snapshot,
            slides: byLine(slides),
            markFades: byLine(markFades),
            textFades: byLine(textFades),
            blocks: blocks,
            visibleTop: shownRect(of: textView).minY
        )
    }

    /// Called before any other edit.
    func cancelPrepared() {
        if !isGrouping { before = nil }
    }

    private var isGrouping = false

    /// Moves from before the first of `edits` to after the last, so what
    /// one key does in two edits never shows the state in between.
    func group(_ edits: () -> Void) {
        isGrouping = true
        edits()
        isGrouping = false
        settle()
    }

    /// Called once a prepared edit is styled and laid out.
    func settle() {
        guard !isGrouping, let before else { return }
        self.before = nil
        guard isEnabled, textView?.chipTransition?.isRunning != true, let textView else { return }
        guard let after = readSnapshot() else { return finish() }
        let old = before.snapshot
        // The lines between the edit and the first one read have no known
        // old place, and would cross the others.
        if let editStart = before.editStart, let first = old.layout.paragraphs.first, editStart < first.start { return finish() }
        // One place can't tell which lines came from where.
        if before.isScattered, old.layout.lineCount != after.layout.lineCount { return finish() }
        let oldLine = ComposerLineMotion.oldLines(from: old.layout, to: after.layout, editStart: before.editStart ?? 0)
        let shifts = ComposerLineMotion.shifts(from: old.layout, to: after.layout, oldLine: oldLine)
        if !needsNewHeight(), pushesFarOutOfView(shifts, in: after, visibleBottom: before.visibleTop + shownRect(of: textView).height) { return finish() }
        nextID += 1
        let timing = Timing(id: nextID, startTime: CACurrentMediaTime(), duration: duration)

        // `textDidChange` can't tell where each line of a longer edit starts
        // now, and the line numbers can.
        func carry<Motion>(_ byLine: [Int: Motion], into running: inout [Int: Motion]) {
            guard let first = after.layout.paragraphs.first?.start, let last = after.layout.paragraphs.last?.start else { return }
            running = running.filter { $0.key < first || $0.key > last }
            for paragraph in after.layout.paragraphs {
                running[paragraph.start] = oldLine(paragraph.line).flatMap { byLine[$0] }
            }
        }
        let wasRunning = isRunning
        carry(before.slides, into: &slides)
        carry(before.markFades, into: &markFades)
        carry(before.textFades, into: &textFades)
        let limit = shownRect(of: textView).height
        for shift in shifts where abs(shift.offset.height) <= limit {
            slides[shift.start, default: []].append(Slide(id: timing.id, offset: shift.offset, startTime: timing.startTime, duration: timing.duration))
        }
        let addedLines = after.layout.lineCount - old.layout.lineCount
        /// Whether an old line is now too far from the visible ones to be read.
        func hasMovedAway(_ line: Int) -> Bool {
            [line, line + addedLines].contains { (0..<after.layout.lineCount).contains($0) && !after.hasRead($0) && oldLine($0) == line }
        }
        for paragraph in after.layout.paragraphs where oldLine(paragraph.line) == nil {
            if !paragraph.isEmpty || paragraph.style.kind == .code && paragraph.length > 0 { textFades[paragraph.start] = timing }
        }
        changeMarks(from: old, to: after, oldLine: oldLine, hasMovedAway: hasMovedAway, timing: timing)
        changeBlocks(from: before, to: after, oldLine: oldLine, hasMovedAway: hasMovedAway, limit: limit, timing: timing)
        guard isRunning else {
            if wasRunning { place() }
            return
        }

        textView.needsLayout = true
        followScroll(from: before.visibleTop, during: timing)
        if hasEasedEdge(), needsNewHeight() { holdForHeight(timing.id) }
        _ = scheduler.schedule(after: .seconds(timing.duration + Self.longestHold)) { [weak self] in
            MainActor.assumeIsolated { self?.end(timing.id) }
        }
    }

    /// Whether the edit pushed lines so far out of view that they would
    /// cover the ones it added for much of their slide.
    private func pushesFarOutOfView(_ shifts: [ComposerLineMotion.Shift], in after: Snapshot, visibleBottom: CGFloat) -> Bool {
        let tops = Dictionary(after.layout.paragraphs.map { ($0.start, $0.top) }, uniquingKeysWith: { first, _ in first })
        return shifts.contains { shift in
            guard shift.offset.height < -Self.longestReach, let top = tops[shift.start] else { return false }
            return top >= visibleBottom && top + shift.offset.height < visibleBottom
        }
    }

    // MARK: Height

    /// Slides that wait for the composer's height to start easing, a frame or
    /// more after the edit. The two share a spring, so lines below the edit
    /// stay still on screen only when they also start together.
    private var held: Set<Int> = []
    private var isHeightChanging = false
    private static let longestHold: CFTimeInterval = 0.1

    private func holdForHeight(_ id: Int) {
        held.insert(id)
        startSlides([id], at: CACurrentMediaTime() + 3600)
        _ = scheduler.schedule(after: .seconds(Self.longestHold)) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.held.contains(id) else { return }
                self.releaseHeld(at: CACurrentMediaTime())
            }
        }
    }

    /// Called as the composer's height is given its animation.
    func heightWillEase() { isHeightChanging = true }

    /// Called with each step of the height.
    func heightDidMove() {
        guard isHeightChanging else { return }
        isHeightChanging = false
        // This step shows at the next frame, half a frame from now on average.
        releaseHeld(at: CACurrentMediaTime() + 0.008)
    }

    private func releaseHeld(at time: CFTimeInterval) {
        guard !held.isEmpty else { return }
        startSlides(held, at: time)
        held = []
        place()
    }

    private func startSlides(_ ids: Set<Int>, at time: CFTimeInterval) {
        slides = slides.mapValues { running in
            running.map { slide in
                guard ids.contains(slide.id) else { return slide }
                var slide = slide
                slide.startTime = time
                return slide
            }
        }
        for motion in blockMotions.indices {
            for index in blockMotions[motion].stretches.indices where ids.contains(blockMotions[motion].stretches[index].timing.id) {
                blockMotions[motion].stretches[index].timing.startTime = time
            }
        }
        if let id = scrollStart?.timing.id, ids.contains(id) { scrollStart?.timing.startTime = time }
    }

    private var duration: CFTimeInterval {
        #if DEBUG
        if let durationOverride { return durationOverride }
        #endif
        return Self.spring.settlingDuration
    }

    private func changeMarks(from old: Snapshot, to new: Snapshot, oldLine: (Int) -> Int?, hasMovedAway: (Int) -> Bool, timing: Timing) {
        var keptLines: Set<Int> = []
        for paragraph in new.layout.paragraphs {
            let line = oldLine(paragraph.line)
            guard let mark = new.marks(ofLine: paragraph.line)?.mark, line.map(old.hasRead) ?? true else { continue }
            let oldMark = line.flatMap { old.marks(ofLine: $0)?.mark }
            if let line, oldMark?.isSameKind(as: mark) == true { keptLines.insert(line) }
            switch ComposerLineMotion.change(from: oldMark, to: mark) {
            case .appears: markFades[paragraph.start] = MarkFade(timing: timing)
            case let .replaces(oldMark): markFades[paragraph.start] = MarkFade(timing: timing, old: oldMark)
            case nil: break
            }
        }
        // Code shows its raw text at once, where the old mark would cover it.
        let nowCode = Set(new.layout.paragraphs.filter { $0.style.kind == .code }.compactMap { oldLine($0.line) })
        for paragraph in old.layout.paragraphs where !nowCode.contains(paragraph.line) && !keptLines.contains(paragraph.line) && !hasMovedAway(paragraph.line) {
            guard let band = old.bands[paragraph.line], let marks = old.marks(ofLine: paragraph.line), marks.mark != nil else { continue }
            let view = ComposerDecorationView()
            view.show(marks, in: band)
            addGhost(view, timing: timing)
        }
    }

    private func changeBlocks(
        from before: Before, to new: Snapshot, oldLine: (Int) -> Int?, hasMovedAway: (Int) -> Bool, limit: CGFloat, timing: Timing
    ) {
        let old = before.snapshot.blocks
        let matches = ComposerLineMotion.oldBlocks(from: old, to: new.blocks, oldLine: oldLine)
        blockMotions = zip(new.blocks, matches).compactMap { block, match in
            guard let match else {
                guard block.lines.lazy.compactMap(oldLine).allSatisfy(before.snapshot.hasRead) else { return nil }
                return BlockMotion(kind: block.kind, start: block.start, minX: block.rect.minX, fadeIn: timing)
            }
            var motion = before.blocks[match] ?? BlockMotion(kind: block.kind, start: block.start, minX: block.rect.minX)
            motion.start = block.start
            motion.minX = block.rect.minX
            let was = old[match].rect
            let stretch = BlockMotion.Stretch(
                timing: timing,
                origin: CGSize(width: was.minX - block.rect.minX, height: was.minY - block.rect.minY),
                size: CGSize(width: was.width - block.rect.width, height: was.height - block.rect.height)
            )
            let lengths = [stretch.origin.width, stretch.origin.height, stretch.size.width, stretch.size.height].map(abs)
            if lengths.contains(where: { $0 >= 0.5 }), abs(stretch.origin.height) <= limit, abs(stretch.size.height) <= limit {
                motion.stretches.append(stretch)
            }
            return motion.fadeIn == nil && motion.stretches.isEmpty ? nil : motion
        }
        for index in old.indices where !matches.contains(index) && !old[index].lines.contains(where: hasMovedAway) {
            let view = ComposerBlockView()
            view.show(old[index].kind, in: old[index].rect)
            addGhost(view, timing: timing)
        }
    }

    private func addGhost(_ view: NSView, timing: Timing) {
        guard let textView else { return }
        textView.addSubview(view, positioned: .below, relativeTo: nil)
        fade(view, isAppearing: false, timing: timing)
        ghosts.append((timing, view))
    }

    /// Called as the text changes, so the slides stay with their paragraphs.
    func textDidChange(_ edit: ComposerChipTransition.Edit) {
        if let start = before?.editStart {
            before?.editStart = min(start, edit.range.location)
        } else {
            before?.editStart = edit.range.location
        }
        before?.addEdit(edit)
        guard isRunning else { return }
        slides = Dictionary(slides.map { (edit.mappingLineStart($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        markFades = Dictionary(markFades.map { (edit.mappingLineStart($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        textFades = Dictionary(textFades.map { (edit.mappingLineStart($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        for index in blockMotions.indices { blockMotions[index].start = edit.mappingLineStart(blockMotions[index].start) }
    }

    func finish() {
        before = nil
        scrollStart = nil
        held = []
        guard isRunning else { return }
        slides = [:]
        markFades = [:]
        textFades = [:]
        blockMotions = []
        for ghost in ghosts { ghost.view.removeFromSuperview() }
        ghosts = []
        place()
    }

    private func end(_ id: Int) {
        guard isRunning else { return }
        slides = slides.mapValues { $0.filter { $0.id != id } }.filter { !$0.value.isEmpty }
        markFades = markFades.filter { $0.value.timing.id != id }
        textFades = textFades.filter { $0.value.id != id }
        for index in blockMotions.indices {
            blockMotions[index].stretches.removeAll { $0.timing.id == id }
            if blockMotions[index].fadeIn?.id == id { blockMotions[index].fadeIn = nil }
        }
        blockMotions.removeAll { $0.fadeIn == nil && $0.stretches.isEmpty }
        for ghost in ghosts where ghost.timing.id == id { ghost.view.removeFromSuperview() }
        ghosts.removeAll { $0.timing.id == id }
        place()
    }

    /// Called after TextKit has given every visible paragraph its view.
    func textViewDidLayout() {
        guard isRunning, let textView else { return }
        // A paragraph's view has no frame until its own layout, which would
        // otherwise follow this one.
        for view in textView.subviews { view.layoutSubtreeIfNeeded() }
        let snapshot = readSnapshot()
        addScrolledDistance(in: snapshot)
        place(snapshot)
    }

    // MARK: Scrolling

    /// An edit's scroll to the caret follows it in the same event.
    private var scrollStart: (timing: Timing, y: CGFloat)?

    private func followScroll(from visibleTop: CGFloat, during timing: Timing) {
        scrollStart = (timing, visibleTop)
        DispatchQueue.main.async { [weak self] in
            guard let self, scrollStart?.timing.id == timing.id else { return }
            // This can run before the layout that follows the edit.
            addScrolledDistance(in: readSnapshot())
            scrollStart = nil
            self.textView?.needsLayout = true
        }
    }

    /// Slides start from where lines were on screen, so a scroll the edit
    /// caused moves every line's start by the same distance. When that takes
    /// every line that was in view far, they all jump: the ones scrolled out
    /// have no views left to slide.
    private func addScrolledDistance(in snapshot: Snapshot?) {
        guard let textView, let snapshot, let (timing, y) = scrollStart else { return }
        let distance = shownRect(of: textView).minY - y
        guard abs(distance) >= 0.5 else { return }
        guard abs(distance) <= shownRect(of: textView).height else {
            // A composer that still has to grow scrolls back once it has.
            if !needsNewHeight() { finish() }
            return
        }
        // Not the scroll's own distance, which can make up for a line height
        // TextKit had estimated.
        let shown = shownRect(of: textView)
        let moves = snapshot.layout.paragraphs.compactMap { paragraph -> CGFloat? in
            let move = distance + (slides[paragraph.start]?.first { $0.id == timing.id }?.offset.height ?? 0)
            guard let band = snapshot.bands[paragraph.line]?.offsetBy(dx: 0, dy: move) else { return nil }
            return band.maxY > shown.minY + 1 && band.minY < shown.maxY - 1 ? abs(move) : nil
        }
        if moves.min() ?? abs(distance) > Self.longestReach { return finish() }
        scrollStart?.y += distance
        for start in snapshot.layout.paragraphs.map(\.start) {
            var running = slides[start] ?? []
            if let index = running.firstIndex(where: { $0.id == timing.id }) {
                running[index].offset.height += distance
            } else {
                running.append(Slide(id: timing.id, offset: CGSize(width: 0, height: distance), startTime: timing.startTime, duration: timing.duration))
            }
            running.removeAll { $0.id == timing.id && abs($0.offset.width) < 0.5 && abs($0.offset.height) < 0.5 }
            slides[start] = running.isEmpty ? nil : running
        }
        for block in snapshot.blocks {
            let index = blockMotions.firstIndex { $0.matches(block) } ?? blockMotions.endIndex
            if index == blockMotions.endIndex {
                blockMotions.append(BlockMotion(kind: block.kind, start: block.start, minX: block.rect.minX))
            }
            if let stretch = blockMotions[index].stretches.firstIndex(where: { $0.timing.id == timing.id }) {
                blockMotions[index].stretches[stretch].origin.height += distance
            } else {
                blockMotions[index].stretches.append(.init(timing: timing, origin: CGSize(width: 0, height: distance), size: .zero))
            }
        }
        for ghost in ghosts where ghost.timing.id == timing.id { ghost.view.frame.origin.y += distance }
    }

    // MARK: Views

    /// `snapshot` is of the current layout.
    private func place(_ snapshot: Snapshot? = nil) {
        guard let textView else { return }
        let snapshot = isRunning ? snapshot ?? readSnapshot() : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeBackdrops(in: textView, snapshot)
        textView.slideSelectedChips(in: bands)
        placeMarks(in: textView, snapshot)
        placeBlocks(in: textView, snapshot)
        clipLines(in: textView)
        // The part of the text that shows only while it slides.
        let edge = textView.visibleRect.maxY
        let pastEdge = edge...(edge + (isRunning ? reachBelow : 0))
        for view in textView.subviews where !(view is ComposerMotionView) {
            if view is NSTextInsertionIndicator {
                sync(view, with: slides(at: view.frame.midY, snapshot))
            } else {
                let holdsParagraphs = holdsParagraphs(view)
                for line in view.subviews {
                    // A paragraph's view reaches as far past its lines as its
                    // glyphs do, so only its middle is sure to be its own.
                    sync(line, with: holdsParagraphs ? slides(at: line.frame.midY, snapshot) : slides(over: line.frame, snapshot))
                    if holdsParagraphs {
                        fadeText(line, snapshot)
                        drawPastEdge(line, pastEdge, of: textView)
                    }
                }
            }
        }
        for backdrop in backdrops {
            drawPastEdge(backdrop, pastEdge, of: textView) { [fadeBands] rect in
                guard let decorations = snapshot?.decorations.withoutMarks(in: fadeBands) else { return false }
                // A bullet's baseline or a box's middle can be just outside.
                let near = rect.offsetBy(dx: backdrop.frame.minX, dy: backdrop.frame.minY).insetBy(dx: 0, dy: -20)
                return decorations.marks(in: near).mark != nil || decorations.chips.contains(where: near.intersects)
                    || decorations.referenceChips.contains { $0.rects.contains(where: near.intersects) }
            }
        }
        for views in markViews.values {
            drawPastEdge(views.new, pastEdge, of: textView)
            if let old = views.old { drawPastEdge(old, pastEdge, of: textView) }
        }
        CATransaction.commit()
    }

    static let pastEdgeLayer = "composer-past-edge"

    /// AppKit draws only the part of a view that its window shows at the
    /// view's final place, even when a slide starts it higher up. An image
    /// stands in for the part below the bottom edge.
    private func drawPastEdge(
        _ view: NSView, _ pastEdge: ClosedRange<CGFloat>, of textView: MarkdownTextView, where hasContent: (CGRect) -> Bool = { _ in true }
    ) {
        let old = view.layer?.sublayers?.first { $0.name == Self.pastEdgeLayer }
        let scale = textView.window?.backingScaleFactor ?? 2
        let origin = view.convert(NSPoint.zero, to: textView).y
        let top = max(view.bounds.minY, ((pastEdge.lowerBound - origin) * scale).rounded(.up) / scale)
        let bottom = min(view.bounds.maxY, pastEdge.upperBound - origin)
        guard isRunning, bottom > top else {
            old?.removeFromSuperlayer()
            return
        }
        // TextKit replaces a paragraph's view when its text changes.
        if let old, old.frame.minY == top, old.frame.maxY >= bottom, !(view is ComposerMotionView) { return }
        old?.removeFromSuperlayer()
        let rect = CGRect(x: view.bounds.minX, y: top, width: view.bounds.width, height: bottom - top)
        guard hasContent(rect), let image = view.bitmapImageRepForCachingDisplay(in: rect) else { return }
        view.cacheDisplay(in: rect, to: image)
        let layer = CALayer()
        layer.name = Self.pastEdgeLayer
        layer.contents = image.cgImage
        layer.contentsScale = scale
        layer.frame = rect
        view.layer?.addSublayer(layer)
    }

    /// Whether `view` is the one TextKit keeps the paragraphs' views in. The
    /// selection's has one view per run of selected lines.
    private func holdsParagraphs(_ view: NSView) -> Bool { view.className.contains("ContentView") }

    /// AppKit draws only the part of a line that a clipping view shows at the
    /// line's final place, and that part is what would slide. So a mask cuts
    /// the lines off instead. While all of the text fits, the eased frame
    /// around the composer does, since the text view shrinks at once and its
    /// last lines slide up from past its new bottom edge.
    private func clipLines(in textView: MarkdownTextView) {
        guard let scrollView = textView.enclosingScrollView else { return }
        let clipView = scrollView.contentView
        let clips = !isRunning
        let fits = textView.frame.height <= clipView.bounds.height + 0.5
        if clips || hasEasedEdge() && fits {
            scrollView.layer?.mask = nil
        } else {
            let mask = scrollView.layer?.mask ?? CALayer()
            mask.backgroundColor = .black
            mask.frame = scrollView.bounds
            if scrollView.layer?.mask == nil { scrollView.layer?.mask = mask }
        }
        for view in [clipView] + textView.subviews where !(view is ComposerMotionView) && view.clipsToBounds != clips {
            if view === clipView || holdsParagraphs(view) { view.clipsToBounds = clips }
        }
    }

    /// Runs `scroll` with the clip view clipping. While it doesn't,
    /// `visibleRect` takes in the space around the scroll view, and AppKit
    /// leaves a caret there without scrolling to it.
    func whileClipping(_ scroll: () -> Void) {
        guard let clipView = textView?.enclosingScrollView?.contentView, !clipView.clipsToBounds else { return scroll() }
        clipView.clipsToBounds = true
        scroll()
        clipView.clipsToBounds = false
    }

    private func sync(_ view: NSView, with slides: [Slide]) {
        guard let layer = view.layer else { return }
        let running = Set((layer.animationKeys() ?? []).filter { $0.hasPrefix("composer-slide-") })
        if running.isEmpty && slides.isEmpty { return }
        let keys = slides.map(\.key)
        for key in running.subtracting(keys) { layer.removeAnimation(forKey: key) }
        for (slide, key) in zip(slides, keys) where !running.contains(key) {
            let from = NSValue(point: NSPoint(x: slide.offset.width, y: slide.offset.height))
            spring(layer, "position", from: from, to: NSValue(point: .zero), key: key, startTime: slide.startTime, duration: slide.duration)
        }
    }

    private func spring(
        _ layer: CALayer, _ keyPath: String, from: NSValue, to: NSValue,
        key: String, startTime: CFTimeInterval, duration: CFTimeInterval
    ) {
        guard let animation = Self.spring.copy() as? CASpringAnimation else { return }
        animation.keyPath = keyPath
        animation.isAdditive = true
        animation.fromValue = from
        animation.toValue = to
        animation.beginTime = layer.convertTime(startTime, from: nil)
        animation.duration = duration
        // The render server can draw a frame timed before `beginTime`.
        animation.fillMode = .backwards
        layer.add(animation, forKey: key)
    }

    private static let fadeDuration: CFTimeInterval = 0.2

    private func fade(_ view: NSView, isAppearing: Bool, timing: Timing) {
        let key = "composer-fade-\(timing.id)"
        view.alphaValue = isAppearing ? 1 : 0
        guard let layer = view.layer, layer.animation(forKey: key) == nil else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = isAppearing ? 0 : 1
        animation.toValue = isAppearing ? 1 : 0
        animation.beginTime = layer.convertTime(timing.startTime, from: nil)
        animation.duration = Self.fadeDuration * SwitchTransitionStyle.slowFactor
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animation.fillMode = .backwards
        layer.add(animation, forKey: key)
    }

    private func fadeText(_ view: NSView, _ snapshot: Snapshot?) {
        let timing = paragraphStart(at: view.frame.midY, snapshot).flatMap { textFades[$0] }
        for key in view.layer?.animationKeys() ?? [] where key.hasPrefix("composer-fade-") && key != timing.map({ "composer-fade-\($0.id)" }) {
            view.layer?.removeAnimation(forKey: key)
        }
        if let timing { fade(view, isAppearing: true, timing: timing) }
    }

    private func placeMarks(in textView: MarkdownTextView, _ snapshot: Snapshot?) {
        var newBands: [CGRect] = []
        for (start, fade) in markFades {
            guard let marks = snapshot?.decorations, let band = band(at: start, in: textView, snapshot), marks.marks(in: band).mark != nil else {
                markFades[start] = nil
                continue
            }
            let mark = marks.marks(in: band)
            newBands.append(band)
            var views = markViews[start] ?? (ComposerDecorationView(), nil)
            // A second edit can replace a mark that is still appearing.
            if fade.old != nil, views.old == nil { views.old = ComposerDecorationView() }
            for view in [views.new, views.old].compactMap(\.self) where view.superview !== textView {
                textView.addSubview(view, positioned: .below, relativeTo: nil)
            }
            views.new.show(mark, in: band)
            self.fade(views.new, isAppearing: true, timing: fade.timing)
            // A new mark fades in at its own column, since its line's text
            // can come from left of the composer's edge.
            var running = slides[start] ?? []
            if fade.old == nil { for index in running.indices { running[index].offset.width = 0 } }
            sync(views.new, with: running)
            if let old = fade.old, let oldView = views.old {
                oldView.show(mark.redrawn(as: old), in: band)
                self.fade(oldView, isAppearing: false, timing: fade.timing)
                sync(oldView, with: running)
            }
            markViews[start] = views
        }
        for (start, views) in markViews where markFades[start] == nil {
            views.new.removeFromSuperview()
            views.old?.removeFromSuperview()
            markViews[start] = nil
        }
        if newBands != fadeBands {
            fadeBands = newBands
            textView.needsDisplay = true
        }
    }

    private func placeBlocks(in textView: MarkdownTextView, _ snapshot: Snapshot?) {
        let blocks = snapshot?.blocks ?? []
        let moving = blockMotions.compactMap { motion in blocks.first(where: motion.matches).map { (motion, $0) } }
        while blockViews.count > moving.count { blockViews.removeLast().removeFromSuperview() }
        while blockViews.count < moving.count {
            let view = ComposerBlockView()
            textView.addSubview(view, positioned: .below, relativeTo: nil)
            blockViews.append(view)
        }
        for (view, (motion, block)) in zip(blockViews, moving) {
            view.show(block.kind, in: block.rect)
            guard let layer = view.layer else { continue }
            if let fadeIn = motion.fadeIn { fade(view, isAppearing: true, timing: fadeIn) }
            let keys = motion.stretches.flatMap { ["composer-stretch-origin-\($0.key)", "composer-stretch-size-\($0.key)"] }
                + [motion.fadeIn.map { "composer-fade-\($0.id)" }].compactMap(\.self)
            for key in layer.animationKeys() ?? [] where key.hasPrefix("composer-") && !keys.contains(key) { layer.removeAnimation(forKey: key) }
            for stretch in motion.stretches where layer.animation(forKey: "composer-stretch-size-\(stretch.key)") == nil {
                let timing = stretch.timing
                let origin = NSValue(point: NSPoint(x: stretch.origin.width, y: stretch.origin.height))
                spring(layer, "position", from: origin, to: NSValue(point: .zero), key: "composer-stretch-origin-\(stretch.key)", startTime: timing.startTime, duration: timing.duration)
                spring(layer, "bounds.size", from: NSValue(size: stretch.size), to: NSValue(size: .zero), key: "composer-stretch-size-\(stretch.key)", startTime: timing.startTime, duration: timing.duration)
            }
        }
        let rects = moving.map(\.1.rect)
        if rects != movingBlocks {
            movingBlocks = rects
            textView.needsDisplay = true
        }
    }

    private func band(at start: Int, in textView: MarkdownTextView, _ snapshot: Snapshot?) -> CGRect? {
        if let band = snapshot?.band(at: start) { return band }
        guard let frame = fragment(at: start)?.layoutFragmentFrame else { return nil }
        return CGRect(x: 0, y: frame.minY + textView.textContainerOrigin.y, width: textView.bounds.width, height: frame.height)
    }

    private func placeBackdrops(in textView: MarkdownTextView, _ snapshot: Snapshot?) {
        var groups: [(slides: [Slide], band: CGRect)] = []
        for start in slides.keys.sorted() {
            guard let running = slides[start], !running.isEmpty, let band = band(at: start, in: textView, snapshot) else { continue }
            if let last = groups.last, areAlike(last.slides, running), abs(last.band.maxY - band.minY) < 0.5 {
                groups[groups.count - 1].band = last.band.union(band)
            } else {
                groups.append((running, band))
            }
        }
        let newBands = groups.map(\.band)
        if newBands != bands {
            bands = newBands
            textView.needsDisplay = true
        }
        while backdrops.count > groups.count { backdrops.removeLast().removeFromSuperview() }
        while backdrops.count < groups.count {
            let backdrop = ComposerLineBackdrop()
            textView.addSubview(backdrop, positioned: .below, relativeTo: nil)
            backdrops.append(backdrop)
        }
        for (backdrop, group) in zip(backdrops, groups) {
            backdrop.frame = group.band
            backdrop.needsDisplay = true
            sync(backdrop, with: group.slides)
        }
    }

    private func areAlike(_ a: [Slide], _ b: [Slide]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.isAlike($1) }
    }

    // MARK: Layout

    private func fragment(at location: Int) -> NSTextLayoutFragment? {
        guard let layoutManager = textView?.textLayoutManager,
              let start = layoutManager.textContentManager?.location(layoutManager.documentRange.location, offsetBy: location),
              let fragment = layoutManager.textLayoutFragment(for: start), fragment.rangeInElement.location.compare(start) == .orderedSame
        else { return nil }
        return fragment
    }

    private func slides(at y: CGFloat, _ snapshot: Snapshot?) -> [Slide] {
        paragraphStart(at: y, snapshot).flatMap { slides[$0] } ?? []
    }

    private func paragraphStart(at y: CGFloat, _ snapshot: Snapshot?) -> Int? {
        if let start = snapshot?.start(at: y) { return start }
        guard let textView, let layoutManager = textView.textLayoutManager, let contentManager = layoutManager.textContentManager,
              let fragment = layoutManager.liveFragment(at: CGPoint(x: 0, y: y - textView.textContainerOrigin.y))
        else { return nil }
        return contentManager.offset(from: layoutManager.documentRange.location, to: fragment.rangeInElement.location)
    }

    /// None when the lines in `frame` don't all slide alike.
    private func slides(over frame: CGRect, _ snapshot: Snapshot?) -> [Slide] {
        let inset = min(5, frame.height / 2)
        let top = slides(at: frame.minY + inset, snapshot)
        return areAlike(top, slides(at: frame.maxY - inset, snapshot)) ? top : []
    }

    /// What the scroll view shows. `visibleRect` grows when `clipLines` lets
    /// lines draw past the text view.
    private func shownRect(of textView: MarkdownTextView) -> CGRect {
        textView.scrolledRect
    }

    private static let longestReach: CGFloat = 60

    /// How far past the bottom edge the lines that still show there reach.
    /// Quick edits add up to more, but their first slides are over by then.
    var reachBelow: CGFloat {
        let farthest = slides.values.map { running in -running.reduce(0) { $0 + $1.offset.height } }.max() ?? 0
        return min(max(0, farthest), Self.longestReach)
    }

    /// What an edit can bring into view, before the composer has its new
    /// height, or scroll out of it: the visible rect, a screenful below it
    /// and the few lines above that are laid out.
    private func reach(of textView: MarkdownTextView) -> CGRect {
        var rect = shownRect(of: textView)
        rect.size.height *= 2
        let top = max(rect.minY - Self.longestReach, textView.laidOutTop)
        rect.size.height += rect.minY - top
        rect.origin.y = top
        return rect
    }

    /// The paragraphs and decorations within `reach`.
    private func readSnapshot() -> Snapshot? {
        guard let textView, let layoutManager = textView.textLayoutManager, let contentManager = layoutManager.textContentManager else { return nil }
        let structure = textView.currentDecorationStructure()
        let lines = structure.lines
        let reach = reach(of: textView)
        guard !reach.isEmpty, !lines.isEmpty else { return nil }
        let origin = textView.textContainerOrigin
        let documentStart = layoutManager.documentRange.location
        let top = max(0, reach.minY - origin.y)
        let first = layoutManager.liveFragment(at: CGPoint(x: 0, y: top))
        // An edit that deletes the end of the text leaves the view below it
        // until the scroll follows. Reading from the start instead would lay
        // out the whole text.
        guard first != nil || top == 0 || textView.laysOutWholeText else { return nil }
        var paragraphs: [ComposerLineMotion.Paragraph] = []
        var bands: [Int: CGRect] = [:]
        var fragments: [(start: Int, band: CGRect)] = []
        layoutManager.enumerateTextLayoutFragments(from: first?.rangeInElement.location ?? documentStart, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            guard frame.minY < reach.maxY else { return false }
            guard let firstLine = fragment.textLineFragments.first else { return true }
            let start = contentManager.offset(from: documentStart, to: fragment.rangeInElement.location)
            let index = MarkdownLineStructure.lineIndex(containing: start, in: lines)
            let line = lines[index]
            let markerLength = max(0, line.contentStart - start)
            func x(at offset: Int, in lineFragment: NSTextLineFragment) -> CGFloat {
                frame.minX + lineFragment.typographicBounds.minX
                    + lineFragment.locationForCharacter(at: min(offset, NSMaxRange(lineFragment.characterRange))).x
            }
            let contentLine = fragment.textLineFragments.first { NSLocationInRange(markerLength, $0.characterRange) } ?? firstLine
            let leading = min(ComposerLineMotion.longestMarker, line.range.length, firstLine.characterRange.length)
            paragraphs.append(.init(
                line: index,
                start: start,
                markerLength: markerLength,
                length: line.range.length,
                contentX: x(at: markerLength, in: contentLine),
                leadingXs: (0..<leading).map { x(at: $0, in: firstLine) },
                top: frame.minY + firstLine.typographicBounds.minY,
                style: .init(line)
            ))
            let band = CGRect(x: 0, y: frame.minY, width: textView.bounds.width, height: frame.height)
            bands[index] = band
            fragments.append((start, band))
            // TextKit puts the empty line after a trailing line break in the
            // fragment above it.
            if let last = lines.last, last.range.length == 0, index == lines.count - 2,
               fragment.textLineFragments.count > 1, let emptyLine = fragment.textLineFragments.last,
               emptyLine.characterRange.length == 0 {
                let bounds = emptyLine.typographicBounds
                paragraphs.append(.init(
                    line: lines.count - 1,
                    start: last.range.location,
                    contentX: frame.minX + bounds.minX,
                    top: frame.minY + bounds.minY,
                    style: .init(last)
                ))
                bands[lines.count - 1] = CGRect(x: 0, y: frame.minY + bounds.minY, width: textView.bounds.width, height: bounds.height)
            }
            return true
        }
        let decorations = textView.decorations(in: reach)
        // A block can start above the first paragraph read, so its lines
        // come from the text.
        func blocks(_ kind: ComposerLineMotion.Block.Kind, _ rects: [CGRect], run: (_ line: Int, CGRect) -> ClosedRange<Int>?) -> [ComposerLineMotion.Block] {
            rects.compactMap { rect in
                guard let inside = paragraphs.first(where: { rect.minY <= $0.top && $0.top < rect.maxY }),
                      let run = run(inside.line, rect)
                else { return nil }
                return .init(kind: kind, rect: rect, lines: run, start: lines[run.lowerBound].range.location)
            }
        }
        let codeBoxes = blocks(.codeBox, decorations.codeBoxes) { line, _ in structure.codeRuns.first { $0.contains(line) } }
        let columnStart = origin.x + (textView.textContainer?.lineFragmentPadding ?? 0)
        let quoteBars = blocks(.quoteBar, decorations.quoteBars) { line, rect in
            structure.quoteRuns.first {
                $0.lines.contains(line) && abs(columnStart + (textView.markdownMetrics?.quoteBarX(level: $0.level) ?? 0) - rect.minX) < 0.5
            }?.lines
        }
        return Snapshot(
            layout: .init(lineCount: lines.count, paragraphs: paragraphs),
            bands: bands,
            fragments: fragments,
            decorations: decorations,
            blocks: codeBoxes + quoteBars
        )
    }
}

private extension ComposerLineMotion.Style {
    init(_ line: MarkdownLine) {
        let kind: Kind = switch line.kind {
        case .plain, .blank: .text
        case .heading: .heading
        case .bullet, .ordered, .task: .listItem
        case .rule: .rule
        case .fence, .code: .code
        }
        self.init(kind: kind, depth: line.depth, quoteLevel: line.quoteLevel)
    }
}

/// A view the controller puts below the text while something moves.
class ComposerMotionView: NSView {
    init() {
        super.init(frame: .zero)
        // Its first animation goes on before the window would give it a layer.
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Draws the bullets, checkboxes and chips of the paragraphs sliding over
/// it, below the selection and the text.
final class ComposerLineBackdrop: ComposerMotionView {
    override func draw(_ dirtyRect: NSRect) {
        guard let textView = superview as? MarkdownTextView, let context = NSGraphicsContext.current?.cgContext else { return }
        context.translateBy(x: -frame.minX, y: -frame.minY)
        textView.drawMovingDecorations(in: frame)
    }
}

/// Draws one line's bullet, checkbox or rule.
final class ComposerDecorationView: ComposerMotionView {
    private var decorations = ComposerDecorations.Decorations()

    func show(_ decorations: ComposerDecorations.Decorations, in band: CGRect) {
        guard decorations != self.decorations || band != frame else { return }
        self.decorations = decorations
        frame = band
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let metrics = (superview as? MarkdownTextView)?.markdownMetrics, let context = NSGraphicsContext.current?.cgContext else { return }
        context.translateBy(x: -frame.minX, y: -frame.minY)
        ComposerDecorations.draw(decorations, in: frame, metrics: metrics)
    }
}

/// A code box or quote bar, drawn by its layer so its size can animate.
final class ComposerBlockView: ComposerMotionView {
    private var kind = ComposerLineMotion.Block.Kind.codeBox

    func show(_ kind: ComposerLineMotion.Block.Kind, in rect: CGRect) {
        self.kind = kind
        frame = rect
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let metrics = (superview as? MarkdownTextView)?.markdownMetrics else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (kind == .codeBox ? ComposerMarkdownMetrics.codeBackground : ComposerMarkdownMetrics.quoteBar).cgColor
        }
        layer?.cornerRadius = kind == .codeBox ? metrics.codeBoxCornerRadius : metrics.quoteBarWidth / 2
    }
}
