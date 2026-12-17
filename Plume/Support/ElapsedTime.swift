import Foundation

/// How long something has been going, in the coarsest terms that still say it.
///
/// Coarse on purpose: a live clock redraws whenever its view does, and a
/// seconds-precise figure past the first minute would rewrite every row for a
/// digit nobody reads.
nonisolated enum ElapsedTime {
    static func formatted(_ elapsed: TimeInterval) -> String {
        let seconds = wholeSeconds(elapsed)
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m"
    }

    /// The completed seconds in `elapsed`. A live clock only redraws on its
    /// ticks, so it reads the second that has run out, and a turn's final
    /// duration must count the same way to match the clock's last reading.
    /// The slack absorbs float error at a tick that lands on a whole second.
    static func wholeSeconds(_ elapsed: TimeInterval) -> Int {
        Int((max(elapsed, 0) + 0.001).rounded(.down))
    }

    /// How often a clock showing `elapsed` has to redraw to stay honest: once
    /// a second while it counts seconds, once a minute after that.
    static func tickInterval(for elapsed: TimeInterval) -> TimeInterval {
        elapsed < 60 ? 1 : 60
    }

    /// The first moment after `date` that a clock started at `start` reads
    /// differently: the next second while it counts seconds, the next minute
    /// after that.
    static func nextLabelChange(since start: Date, after date: Date) -> Date {
        let elapsed = max(date.timeIntervalSince(start), 0)
        let unit: TimeInterval = elapsed < 59.999 ? 1 : 60
        let ticks = (elapsed / unit + 0.001).rounded(.down) + 1
        return start.addingTimeInterval(ticks * unit)
    }
}
