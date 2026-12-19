#if DEBUG
import AppKit
import OSLog

/// Times a task switch from the selection change to the frame that shows the
/// new chat's rows, for `SmokeHarness`'s selection cycling and the control
/// server's `selectTask`.
///
/// A run-loop observer ordered after Core Animation's commit marks the end of
/// each main-thread turn, so "visible" is the end of the first turn in which
/// the chat list placed realized rows. A switch to a tab with no rows to show
/// ends with its first turn.
@MainActor
enum SwitchLatencyProbe {
    private struct Run {
        var label: String
        var start: CFTimeInterval
        var tabID: UUID?
        var expectsRows: Bool
        var timeout: TimeInterval
        var completion: ((SwitchLatencyMeasurement) -> Void)?
        var turns = 0
        var firstTurnEnd: CFTimeInterval?
        var rowsPlaced: CFTimeInterval?
        var spans: [String: SwitchLatencySpan] = [:]
        /// Rows count only once one of this message's pieces is realized.
        var awaitedMessageID: String?
        var turnStart: CFTimeInterval?
        var longestTurn: CFTimeInterval = 0
        var busy: CFTimeInterval = 0
        var hitches = SwitchHitches()
        var turnMs: [Double] = []
        /// Waits for `ContentReadiness` as well as for rows.
        var awaitsReady = false
        var ready: CFTimeInterval?
        var visible: CFTimeInterval?
        /// Waits for a switch transition to finish revealing the content.
        var awaitsReveal = false
        var revealed: CFTimeInterval?
        var marks: [(name: String, at: CFTimeInterval, committed: CFTimeInterval?)] = []
        /// The measurement runs on at least until this mark is reached.
        var awaitedMark: String?
    }

    private static var run: Run?
    private static var observer: CFRunLoopObserver?
    private static var wakeObserver: CFRunLoopObserver?

    /// The message the running measurement waits to see, if any.
    static var awaitedMessageID: String? { run?.awaitedMessageID }

    /// Rows count only when `tabID` places them, when given: the list
    /// controller of the tab being left can lay out in the same turn.
    static func begin(
        _ label: String,
        tabID: UUID? = nil,
        expectsRows: Bool = true,
        timeout: TimeInterval = 2,
        awaitingMessageID: String? = nil,
        awaitsReady: Bool = false,
        awaitingMark: String? = nil,
        completion: ((SwitchLatencyMeasurement) -> Void)? = nil
    ) {
        if run != nil { finish(at: CACurrentMediaTime(), timedOut: true) }
        let start = CACurrentMediaTime()
        run = Run(
            label: label, start: start, tabID: tabID,
            expectsRows: expectsRows, timeout: timeout, completion: completion,
            awaitedMessageID: awaitingMessageID, turnStart: start, awaitsReady: awaitsReady, awaitedMark: awaitingMark
        )
        installObserver()
        // A main thread with nothing to do never ends a turn, so wake it.
        let started = run?.start
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout + 0.05) {
            MainActor.assumeIsolated {
                guard run?.start == started else { return }
                turnEnded()
            }
        }
    }

    /// Times a posted click from just before its mouse-down, marking the
    /// mouse-down and mouse-up as the app's own event monitors see them. The
    /// measurement runs on at least until the mouse-up's turn ends.
    static func measureClick(
        _ label: String = "click",
        timeout: TimeInterval,
        tabID: UUID? = nil,
        expectsRows: Bool = false,
        awaitsReady: Bool = false,
        beforeClick: () -> Void = {},
        click: () async -> Void
    ) async -> SwitchLatencyMeasurement? {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            mark(event.type == .leftMouseDown ? "mouseDown" : "mouseUp")
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }
        var result: SwitchLatencyMeasurement?
        var ended = false
        begin(
            label, tabID: tabID, expectsRows: expectsRows, timeout: timeout,
            awaitsReady: awaitsReady, awaitingMark: "mouseUp"
        ) { result = $0; ended = true }
        beforeClick()
        await click()
        while !ended, run != nil { try? await Task.sleep(for: .milliseconds(10)) }
        return result
    }

    /// Ends the running measurement without reporting it.
    static func cancel() {
        run = nil
        removeObserver()
    }

    /// Also feeds `ScrollHitchProbe` while a `scrollChat` runs.
    static func time<T>(_ name: String, _ body: () -> T) -> T {
        guard run != nil || ScrollHitchProbe.isActive else { return body() }
        let began = CACurrentMediaTime()
        defer {
            let elapsed = (CACurrentMediaTime() - began) * 1000
            run?.spans[name, default: SwitchLatencySpan(name: name)].add(ms: elapsed)
            ScrollHitchProbe.record(name, ms: elapsed)
        }
        return body()
    }

    static func note(_ name: String) {
        ScrollHitchProbe.record(name, ms: nil)
        guard run != nil else { return }
        run?.spans[name, default: SwitchLatencySpan(name: name)].count += 1
    }

    /// Records the first time the running measurement reaches `name`, and the
    /// end of the turn that reached it, whose commit put it on screen.
    static func mark(_ name: String) {
        guard let current = run, !current.marks.contains(where: { $0.name == name }) else { return }
        run?.marks.append((name, CACurrentMediaTime(), nil))
    }

    /// `showsMessage` answers whether a piece of the awaited message is
    /// realized; it is only called while a measurement awaits one.
    static func noteRowsPlaced(tabID: UUID?, showsMessage: (String) -> Bool = { _ in true }) {
        guard let current = run, current.rowsPlaced == nil else { return }
        if let expected = current.tabID, expected != tabID { return }
        if let awaited = current.awaitedMessageID, !showsMessage(awaited) { return }
        run?.rowsPlaced = CACurrentMediaTime()
    }

    /// The tab's content became ready; the measurement ends with this turn.
    static func noteReady() {
        guard run != nil, run?.ready == nil else { return }
        run?.ready = CACurrentMediaTime()
    }

    /// A switch transition started, so the measurement runs on until it
    /// has revealed the content and its animation has finished.
    static func awaitReveal() {
        guard run != nil else { return }
        run?.awaitsReveal = true
        run?.revealed = nil
    }

    static func noteRevealed() {
        guard run != nil, run?.revealed == nil else { return }
        run?.revealed = CACurrentMediaTime()
    }

    private static func installObserver() {
        guard observer == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Int.max) { _, _ in
            MainActor.assumeIsolated { turnEnded() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        let wakeObserver = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, Int.min) { _, _ in
            MainActor.assumeIsolated { run?.turnStart = CACurrentMediaTime() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), wakeObserver, .commonModes)
        self.wakeObserver = wakeObserver
    }

    private static func removeObserver() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        if let wakeObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), wakeObserver, .commonModes) }
        observer = nil
        wakeObserver = nil
    }

    private static func turnEnded() {
        guard var current = run else { return }
        let now = CACurrentMediaTime()
        current.turns += 1
        if current.firstTurnEnd == nil { current.firstTurnEnd = now }
        for index in current.marks.indices where current.marks[index].committed == nil {
            current.marks[index].committed = now
        }
        if let turnStart = current.turnStart {
            let turn = now - turnStart
            current.longestTurn = max(current.longestTurn, turn)
            current.busy += turn
            current.hitches.count(turnMs: turn * 1000)
            current.turnMs.append((turn * 100_000).rounded() / 100)
            current.turnStart = now
        }
        if current.visible == nil, current.rowsPlaced != nil || !current.expectsRows {
            current.visible = now
        }
        run = current
        let reachedMark = current.awaitedMark.map { name in current.marks.contains { $0.name == name } } ?? true
        if reachedMark, current.visible != nil, current.ready != nil || !current.awaitsReady,
           current.revealed != nil || !current.awaitsReveal {
            finish(at: now, timedOut: false)
        } else if now - current.start > current.timeout {
            finish(at: now, timedOut: true)
        }
    }

    private static func finish(at now: CFTimeInterval, timedOut: Bool) {
        guard let current = run else { return }
        run = nil
        removeObserver()
        let ms = { (t: CFTimeInterval) in (t - current.start) * 1000 }
        let measurement = SwitchLatencyMeasurement(
            label: current.label,
            firstTurnMs: ms(current.firstTurnEnd ?? now),
            rowsPlacedMs: current.rowsPlaced.map(ms),
            visibleMs: ms(current.visible ?? now),
            readyMs: current.ready.map(ms),
            revealedMs: current.revealed.map(ms),
            turns: current.turns,
            expectsRows: current.expectsRows,
            timedOut: timedOut,
            spans: current.spans.values.sorted { $0.name < $1.name },
            longestTurnMs: current.longestTurn * 1000,
            busyMs: current.busy * 1000,
            hitchesOver16: current.hitches.over16,
            hitchesOver33: current.hitches.over33,
            turnMs: current.turnMs,
            marks: current.marks.isEmpty ? nil : current.marks.map {
                SwitchLatencyMark(name: $0.name, ms: ms($0.at), committedMs: $0.committed.map(ms))
            }
        )
        Log.app.info("switch-latency \(measurement.logLine, privacy: .public)")
        current.completion?(measurement)
    }
}

nonisolated struct SwitchLatencySpan: Codable, Equatable {
    var name: String
    var count = 0
    var ms = 0.0

    mutating func add(ms elapsed: Double) {
        count += 1
        ms += elapsed
    }
}

nonisolated struct SwitchLatencyMark: Codable, Equatable {
    var name: String
    var ms: Double
    /// The end of the turn that reached the mark.
    var committedMs: Double?
}

/// One switch, in milliseconds from the selection change, or from the
/// mouse-down for a switch made by a click.
nonisolated struct SwitchLatencyMeasurement: Codable, Equatable {
    var label: String
    /// The end of the first main-thread turn after the selection changed.
    var firstTurnMs: Double
    /// When the target tab's chat list first placed rows; nil when it placed none.
    var rowsPlacedMs: Double?
    /// The end of the turn whose commit showed those rows, or of the first
    /// turn when the tab has no rows to show.
    var visibleMs: Double
    /// When `ContentReadiness` reported the tab ready, after its frame committed.
    var readyMs: Double? = nil
    /// When the switch transition finished revealing the content.
    var revealedMs: Double? = nil
    var turns: Int
    var expectsRows: Bool
    /// The tab placed no rows within the timeout, or another switch began first.
    var timedOut: Bool
    var spans: [SwitchLatencySpan]
    /// The longest single main-thread turn, the worst hitch the reader saw.
    var longestTurnMs: Double?
    /// Every main-thread turn's time added up.
    var busyMs: Double?
    /// Turns longer than one 60 Hz frame, and longer than two.
    var hitchesOver16: Int?
    var hitchesOver33: Int?
    /// Every main-thread turn's length, in order.
    var turnMs: [Double]? = nil
    var marks: [SwitchLatencyMark]? = nil

    var logLine: String {
        let round = { (value: Double) in Int(value.rounded()) }
        var parts = [label, "firstTurn=\(round(firstTurnMs))ms"]
        if let rowsPlacedMs { parts.append("rowsPlaced=\(round(rowsPlacedMs))ms") }
        parts.append(timedOut ? "timedOut" : "visible=\(round(visibleMs))ms")
        if let readyMs { parts.append("ready=\(round(readyMs))ms") }
        if let revealedMs { parts.append("revealed=\(round(revealedMs))ms") }
        parts.append("turns=\(turns)")
        if let longestTurnMs { parts.append("longestTurn=\(round(longestTurnMs))ms") }
        if let hitchesOver16, let hitchesOver33 { parts.append("hitches=\(hitchesOver16)/\(hitchesOver33)") }
        parts += (marks ?? []).map { "\($0.name)@\(round($0.ms))ms" }
        parts += spans.map { "\($0.name)=\(round($0.ms))ms/\($0.count)" }
        return parts.joined(separator: " ")
    }
}

/// Main-thread turns that missed a 60 Hz frame.
nonisolated struct SwitchHitches: Equatable {
    static let frameMs = 1000.0 / 60

    var over16 = 0
    var over33 = 0

    mutating func count(turnMs: Double) {
        if turnMs > Self.frameMs { over16 += 1 }
        if turnMs > 2 * Self.frameMs { over33 += 1 }
    }
}

nonisolated extension [Double] {
    /// Over ascending samples, the smallest one that at least `quantile` of
    /// them are at or below.
    func nearestRank(_ quantile: Double) -> Double {
        self[Swift.max(Int((quantile * Double(count)).rounded(.up)), 1) - 1]
    }

    /// Over ascending, non-empty samples.
    var median: Double {
        count % 2 == 1 ? self[count / 2] : (self[count / 2 - 1] + self[count / 2]) / 2
    }
}

nonisolated struct LatencySummary: Codable, Equatable {
    var count: Int
    var median: Double
    var p90: Double
    var min: Double
    var max: Double

    init?(_ samples: [Double]) {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        count = sorted.count
        median = sorted.median
        p90 = sorted.nearestRank(0.9)
        min = sorted[0]
        max = sorted[count - 1]
    }
}

/// Every measured switch into one task, and their summaries. Timed-out
/// samples stay in `samples` but are left out of the summaries.
nonisolated struct SwitchLatencyReport: Codable, Equatable {
    nonisolated struct SpanSummary: Codable, Equatable {
        var name: String
        /// Summarized over the samples that recorded the span at all.
        var ms: LatencySummary
        var medianCount: Double
    }

    nonisolated struct MarkSummary: Codable, Equatable {
        var name: String
        var ms: LatencySummary
        var committedMs: LatencySummary?
    }

    var samples: [SwitchLatencyMeasurement]
    var timedOut: Int
    var visibleMs: LatencySummary?
    var readyMs: LatencySummary?
    var revealedMs: LatencySummary?
    var firstTurnMs: LatencySummary?
    var rowsPlacedMs: LatencySummary?
    var longestTurnMs: LatencySummary?
    var busyMs: LatencySummary?
    var hitchesOver16: LatencySummary?
    var hitchesOver33: LatencySummary?
    var spans: [SpanSummary]
    var marks: [MarkSummary]? = nil

    init(samples: [SwitchLatencyMeasurement]) {
        self.samples = samples
        let complete = samples.filter { !$0.timedOut }
        timedOut = samples.count - complete.count
        visibleMs = LatencySummary(complete.map(\.visibleMs))
        readyMs = LatencySummary(complete.compactMap(\.readyMs))
        revealedMs = LatencySummary(complete.compactMap(\.revealedMs))
        firstTurnMs = LatencySummary(complete.map(\.firstTurnMs))
        rowsPlacedMs = LatencySummary(complete.compactMap(\.rowsPlacedMs))
        longestTurnMs = LatencySummary(complete.compactMap(\.longestTurnMs))
        busyMs = LatencySummary(complete.compactMap(\.busyMs))
        hitchesOver16 = LatencySummary(complete.compactMap(\.hitchesOver16).map(Double.init))
        hitchesOver33 = LatencySummary(complete.compactMap(\.hitchesOver33).map(Double.init))
        let names = Set(complete.flatMap { $0.spans.map(\.name) }).sorted()
        spans = names.compactMap { name in
            let recorded = complete.compactMap { $0.spans.first { $0.name == name } }
            guard let ms = LatencySummary(recorded.map(\.ms)),
                  let counts = LatencySummary(recorded.map { Double($0.count) })
            else { return nil }
            return SpanSummary(name: name, ms: ms, medianCount: counts.median)
        }
        var markNames: [String] = []
        for mark in complete.flatMap({ $0.marks ?? [] }) where !markNames.contains(mark.name) { markNames.append(mark.name) }
        let markSummaries = markNames.compactMap { name -> MarkSummary? in
            let recorded = complete.compactMap { $0.marks?.first { $0.name == name } }
            guard let ms = LatencySummary(recorded.map(\.ms)) else { return nil }
            return MarkSummary(name: name, ms: ms, committedMs: LatencySummary(recorded.compactMap(\.committedMs)))
        }
        marks = markSummaries.isEmpty ? nil : markSummaries
    }
}
#endif
