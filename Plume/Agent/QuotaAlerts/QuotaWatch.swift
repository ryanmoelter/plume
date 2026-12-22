import Foundation

/// Which quota thresholds one agent tab still has to hear about.
///
/// Each threshold fires once per window. The watch ends when its shortest
/// window resets, by a reading of the next window or by its reset time
/// passing. `docs/cli.md` ("Quota alerts") is the reference.
nonisolated struct QuotaWatch: Codable, Equatable {
    /// 100 fires only while usage credits are on.
    static let defaultThresholds = [70, 90, 95, 100]

    /// One quota window as a store reports it.
    struct Reading: Equatable {
        let id: String
        /// "5h", "Fable 7d", "Gemini 5h".
        let label: String
        let percent: Int
        let resetsAt: Date?
        let length: TimeInterval?
    }

    struct Alert: Equatable {
        let windowID: String
        let label: String
        let percent: Int
        let resetsAt: Date?
        /// The highest threshold the reading passed.
        let threshold: Int
    }

    enum Outcome: Equatable {
        /// Empty when the reading passed no threshold.
        case watching([Alert])
        case ended
    }

    struct Window: Codable, Equatable {
        var label: String
        var length: TimeInterval?
        var resetsAt: Date?
        var fired: Set<Int> = []
        /// Until a window is used, its reset time rolls forward with the clock.
        var hasUsage = false
    }

    /// How far a provider's `resetsAt` wanders between readings of one window.
    private static let drift: TimeInterval = 5 * 60
    /// Smaller moves aren't worth a save.
    private static let recordedDrift: TimeInterval = 60

    let providerID: String
    private(set) var thresholds: [Int]
    private(set) var isQuiet: Bool
    private(set) var windows: [String: Window] = [:]

    init(providerID: String, thresholds: [Int] = defaultThresholds, isQuiet: Bool = false, readings: [Reading], now: Date) {
        self.providerID = providerID
        self.thresholds = Self.normalized(thresholds)
        self.isQuiet = isQuiet
        for reading in readings {
            windows[reading.id] = Self.baseline(reading, passed: self.thresholds, now: now)
        }
    }

    static func normalized(_ thresholds: [Int]) -> [Int] { Set(thresholds).sorted() }

    // MARK: - The end

    /// The shortest window, and among equals the one in use that resets first.
    var endWindow: (id: String, window: Window)? {
        windows.min { lhs, rhs in
            let key = { (window: Window) in
                (window.length ?? .infinity, window.hasUsage ? 0 : 1, window.resetsAt ?? .distantFuture)
            }
            let (left, right) = (key(lhs.value), key(rhs.value))
            return left == right ? lhs.key < rhs.key : left < right
        }.map { ($0.key, $0.value) }
    }

    /// Nil until a reading says when the shortest window resets.
    var endsAt: Date? { endWindow?.window.resetsAt }

    func hasEnded(at now: Date) -> Bool { endsAt.map { $0 <= now } ?? false }

    // MARK: - Readings

    /// Takes readings that have just arrived. Never pass one restored at launch.
    mutating func record(_ readings: [Reading], creditsAreOn: Bool, now: Date) -> Outcome {
        guard !hasEnded(at: now) else { return .ended }
        let endID = endWindow?.id
        var alerts: [Alert] = []
        for reading in readings where reading.resetsAt.map({ $0 > now }) ?? true {
            var window = windows[reading.id] ?? Window(label: reading.label, length: reading.length)
            if Self.isNextWindow(reading, after: window, now: now) {
                if reading.id == endID { return .ended }
                window = Window(label: reading.label, length: reading.length)
            }
            window.adopt(reading, ignoringDriftBelow: Self.recordedDrift)
            let passed = thresholds.filter {
                $0 <= reading.percent && !window.fired.contains($0) && ($0 < 100 || creditsAreOn)
            }
            if let highest = passed.max() {
                window.fired.formUnion(passed)
                alerts.append(Alert(
                    windowID: reading.id, label: reading.label, percent: reading.percent,
                    resetsAt: reading.resetsAt ?? window.resetsAt, threshold: highest
                ))
            }
            if windows[reading.id] != window { windows[reading.id] = window }
        }
        return .watching(alerts)
    }

    /// Replaces the settings. What has fired stays fired, and an added
    /// threshold that usage is already past counts as fired.
    mutating func update(thresholds new: [Int], isQuiet: Bool, readings: [Reading], now: Date) {
        let new = Self.normalized(new)
        let added = new.filter { !thresholds.contains($0) }
        for reading in readings {
            let baseline = Self.baseline(reading, passed: added, now: now)
            if windows[reading.id] == nil {
                windows[reading.id] = Self.baseline(reading, passed: new, now: now)
            } else {
                windows[reading.id]?.fired.formUnion(baseline.fired)
            }
        }
        thresholds = new
        self.isQuiet = isQuiet
    }

    /// The thresholds still to fire in a window, all of them in one not heard yet.
    func ahead(in windowID: String) -> [Int] {
        thresholds.filter { windows[windowID]?.fired.contains($0) != true }
    }

    /// A window whose reset time has passed is empty, whatever it last read.
    private static func baseline(_ reading: Reading, passed thresholds: [Int], now: Date) -> Window {
        let hasReset = reading.resetsAt.map { $0 <= now } ?? false
        let percent = hasReset ? 0 : reading.percent
        return Window(
            label: reading.label,
            length: reading.length,
            resetsAt: hasReset ? nil : reading.resetsAt,
            fired: Set(thresholds.filter { $0 <= percent }),
            hasUsage: percent > 0
        )
    }

    private static func isNextWindow(_ reading: Reading, after window: Window, now: Date) -> Bool {
        if let old = window.resetsAt, old <= now { return true }
        guard window.hasUsage else { return false }
        guard let new = reading.resetsAt else { return reading.percent == 0 }
        guard let old = window.resetsAt else { return false }
        let shift = new.timeIntervalSince(old)
        if shift > (reading.length.map { $0 / 2 } ?? 30 * 60) { return true }
        return shift > drift && reading.percent < (window.fired.max() ?? 0)
    }
}

nonisolated private extension QuotaWatch.Window {
    mutating func adopt(_ reading: QuotaWatch.Reading, ignoringDriftBelow drift: TimeInterval) {
        label = reading.label
        length = reading.length
        if reading.percent > 0 { hasUsage = true }
        guard let new = reading.resetsAt else { return }
        if let resetsAt, abs(new.timeIntervalSince(resetsAt)) <= drift { return }
        resetsAt = new
    }
}
