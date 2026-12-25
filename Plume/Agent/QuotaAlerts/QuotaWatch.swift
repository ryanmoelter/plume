import Foundation

/// Which quota thresholds one agent tab still has to hear about.
///
/// Each threshold fires once per window. A provider may count some models
/// apart, and nothing says which group serves the tab, so each group is
/// watched until its own shortest window resets, by a reading of the next
/// window or by its reset time passing. The watch ends once no group in use
/// is left: one is in use while that shortest window has usage. `docs/cli.md`
/// ("Quota alerts") is the reference.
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
        /// The models the window counts, or empty for a provider that counts
        /// them all together.
        var group = ""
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
        /// `alerts` is empty when the reading passed no threshold.
        /// `endedWindows` are the windows whose reset ended a group.
        case watching([Alert], endedWindows: Set<String>)
        case ended(Set<String>)
    }

    struct Window: Codable, Equatable {
        var label: String
        var length: TimeInterval?
        var resetsAt: Date?
        var fired: Set<Int> = []
        /// Until a window is used, its reset time rolls forward with the clock.
        var hasUsage = false
        var group = ""
    }

    /// How far a provider's `resetsAt` wanders between readings of one window.
    private static let drift: TimeInterval = 5 * 60
    /// Smaller moves aren't worth a save.
    private static let recordedDrift: TimeInterval = 60

    let providerID: String
    private(set) var thresholds: [Int]
    private(set) var isQuiet: Bool
    private(set) var windows: [String: Window] = [:]
    private(set) var endedGroups: Set<String> = []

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

    /// The window whose reset ends its group: the shortest, and among equals
    /// the one in use that resets first.
    private func endWindow(of group: String) -> (id: String, window: Window)? {
        windows.filter { $0.value.group == group }.min { lhs, rhs in
            let key = { (window: Window) in
                (window.length ?? .infinity, window.hasUsage ? 0 : 1, window.resetsAt ?? .distantFuture)
            }
            let (left, right) = (key(lhs.value), key(rhs.value))
            return left == right ? lhs.key < rhs.key : left < right
        }.map { ($0.key, $0.value) }
    }

    var groups: Set<String> { Set(windows.values.map(\.group)) }

    private var endWindows: [(id: String, window: Window)] { groups.compactMap(endWindow(of:)) }

    private static func resetTime(of window: Window) -> Date? { window.hasUsage ? window.resetsAt : nil }

    /// The window whose reset ends the watch: the last to reset of those that
    /// end a group, passing over groups not in use while another is.
    var endWindow: (id: String, window: Window)? {
        endWindows.max { lhs, rhs in
            let key = { (window: Window) in
                (window.hasUsage ? 1 : 0, Self.resetTime(of: window) ?? .distantFuture, window.length ?? .infinity)
            }
            let (left, right) = (key(lhs.window), key(rhs.window))
            return left == right ? lhs.id > rhs.id : left < right
        }
    }

    /// Nil until that window is in use and a reading says when it resets.
    var endsAt: Date? { endWindow.flatMap { Self.resetTime(of: $0.window) } }

    /// When the clock next ends a group.
    var nextGroupEnd: Date? { endWindows.compactMap { Self.resetTime(of: $0.window) }.min() }

    var hasEnded: Bool { !endedGroups.isEmpty && !endWindows.contains(where: \.window.hasUsage) }

    /// Ends the groups whose reset time has passed, and returns the windows
    /// that ended them.
    mutating func endPassedGroups(at now: Date) -> Set<String> {
        let passed = endWindows.filter { Self.resetTime(of: $0.window).map { $0 <= now } ?? false }
        for end in passed { endGroup(end.window.group) }
        return Set(passed.map(\.id))
    }

    private mutating func endGroup(_ group: String) {
        endedGroups.insert(group)
        windows = windows.filter { $0.value.group != group }
    }

    // MARK: - Readings

    /// Takes readings that have just arrived. Never pass one restored at launch.
    mutating func record(_ readings: [Reading], creditsAreOn: Bool, now: Date) -> Outcome {
        var endedWindows = endPassedGroups(at: now)
        let endIDs = Set(endWindows.map(\.id))
        var alerts: [(group: String, alert: Alert)] = []
        for reading in readings where reading.resetsAt.map({ $0 > now }) ?? true {
            guard !endedGroups.contains(reading.group) else { continue }
            var window = windows[reading.id] ?? Window(reading)
            if Self.isNextWindow(reading, after: window, now: now) {
                if endIDs.contains(reading.id) {
                    endGroup(reading.group)
                    endedWindows.insert(reading.id)
                    continue
                }
                window = Window(reading)
            }
            window.adopt(reading, ignoringDriftBelow: Self.recordedDrift)
            let passed = thresholds.filter {
                $0 <= reading.percent && !window.fired.contains($0) && ($0 < 100 || creditsAreOn)
            }
            if let highest = passed.max() {
                window.fired.formUnion(passed)
                alerts.append((reading.group, Alert(
                    windowID: reading.id, label: reading.label, percent: reading.percent,
                    resetsAt: reading.resetsAt ?? window.resetsAt, threshold: highest
                )))
            }
            if windows[reading.id] != window { windows[reading.id] = window }
        }
        guard !hasEnded else { return .ended(endedWindows) }
        return .watching(alerts.filter { !endedGroups.contains($0.group) }.map(\.alert), endedWindows: endedWindows)
    }

    /// Replaces the settings. What has fired stays fired, and an added
    /// threshold that usage is already past counts as fired. A group that has
    /// ended is watched again.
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
        endedGroups = []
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
            hasUsage: percent > 0,
            group: reading.group
        )
    }

    private static func isNextWindow(_ reading: Reading, after window: Window, now: Date) -> Bool {
        guard window.hasUsage else { return false }
        if let old = window.resetsAt, old <= now { return true }
        guard let new = reading.resetsAt else { return reading.percent == 0 }
        guard let old = window.resetsAt else { return false }
        let shift = new.timeIntervalSince(old)
        if shift > (reading.length.map { $0 / 2 } ?? 30 * 60) { return true }
        return shift > drift && reading.percent < (window.fired.max() ?? 0)
    }
}

nonisolated private extension QuotaWatch.Window {
    init(_ reading: QuotaWatch.Reading) {
        self.init(label: reading.label, length: reading.length, group: reading.group)
    }

    mutating func adopt(_ reading: QuotaWatch.Reading, ignoringDriftBelow drift: TimeInterval) {
        label = reading.label
        length = reading.length
        if reading.percent > 0 { hasUsage = true }
        guard let new = reading.resetsAt else { return }
        if let resetsAt, abs(new.timeIntervalSince(resetsAt)) <= drift { return }
        resetsAt = new
    }
}
