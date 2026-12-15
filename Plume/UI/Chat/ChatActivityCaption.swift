import SwiftUI

/// One line saying what a turn is doing: a glyph, text that wipes as it
/// changes, and a clock after it. The turn's toggle row and the working
/// indicator both draw it, so the two read alike.
///
/// The text stays one `FadeWipeText` whatever the caption shows, so a turn
/// finishing wipes its activity to "Worked for …" rather than swapping rows.
/// The clock rides inside the wipe, right after its text. Outside it, the
/// clock would wait where the wider text ends for the whole wipe, then slide
/// back, and a label changing every second or two would never settle.
struct ChatActivityCaption: View, ThemedView {
    enum Glyph: Equatable {
        case none
        case ellipsis
        case subagents
    }

    enum Caption: Equatable {
        /// The working verb, which rotates over the turn.
        case verb
        case fixed(String)
    }

    @Environment(\.theme) var theme

    var glyph: Glyph
    var caption: Caption
    /// What the text belongs to; a new key changes it without a wipe.
    var wipeKey: AnyHashable?
    /// Where the clock counts from. Nil draws no clock.
    var clockStart: Date?
    /// Picks the verb, so every caption of one turn names the same one.
    var verbSeed: Date?
    /// Dimmed text after the caption that never truncates, such as a
    /// summarized turn's duration.
    var trailing: String?

    var body: some View {
        HStack(spacing: 6) {
            switch glyph {
            case .none:
                EmptyView()
            case .ellipsis:
                WorkingEllipsis(color: colors.activity)
                    .transition(.opacity)
            case .subagents:
                Image(systemName: StatusSymbol.subagents.filled)
                    .foregroundStyle(colors.activity)
                    .transition(.opacity)
            }
            // Ticks only while something in it changes with time. The digits
            // change without an animation on purpose: animating a `Text` on
            // every tick kept an interpolation running most of the time and
            // cost a measurable share of the main thread.
            TimelineView(ChatActivitySchedule(clockStart: clockStart, verbSeed: caption == .verb ? verbSeed : nil)) { context in
                HStack(spacing: 4) {
                    FadeWipeText(text(at: context.date), key: wipeKey) { text in
                        Self.line(text, clock: clockStart.map { ElapsedTime.formatted(context.date.timeIntervalSince($0)) })
                    }
                    if let trailing {
                        Text(trailing)
                            .fixedSize()
                            .emphasis(.subtle)
                            .transition(.opacity)
                    }
                }
                .emphasis(.secondary)
                .animation(.easeOut(duration: 0.3), value: trailing)
            }
        }
        .font(typography.caption.font)
        .monospacedDigit()
        // A turn finishing drops the glyph as its text wipes; easing it out
        // keeps the line from jumping left under the wipe.
        .animation(FadeWipeText<Text>.wipe, value: glyph)
    }

    private static func line(_ text: String, clock: String?) -> some View {
        HStack(spacing: 4) {
            Text(text).lineLimit(1)
            if let clock {
                Text(clock).fixedSize()
            }
        }
    }

    private func text(at now: Date) -> String {
        switch caption {
        case .fixed(let caption):
            return caption
        case .verb:
            guard let verbSeed else { return "Working…" }
            return "\(WorkingVerb.forTurn(startedAt: verbSeed, elapsed: now.timeIntervalSince(verbSeed)))…"
        }
    }
}

/// Ticks for whichever of the clock and the verb is showing, and never when
/// neither is, so a finished turn's row draws once.
struct ChatActivitySchedule: TimelineSchedule {
    var clockStart: Date?
    var verbSeed: Date?

    func entries(from startDate: Date, mode: Mode) -> AnyIterator<Date> {
        var next: Date? = startDate
        return AnyIterator {
            guard let entry = next else { return nil }
            next = nextTick(after: entry)
            return entry
        }
    }

    /// A clock that changes only once a minute still redraws this often, so
    /// a missed tick never leaves it stale for long.
    static let maximumInterval: TimeInterval = WorkingVerb.slotDuration

    /// Clock ticks land where the figure changes, on whole intervals from
    /// `clockStart`, rather than an interval after whenever the row mounted.
    func nextTick(after date: Date) -> Date? {
        var ticks: [Date] = []
        if let clockStart {
            let elapsed = max(date.timeIntervalSince(clockStart), 0)
            let interval = ElapsedTime.tickInterval(for: elapsed)
            let aligned = clockStart.addingTimeInterval(((elapsed / interval).rounded(.down) + 1) * interval)
            ticks.append(min(aligned, date.addingTimeInterval(Self.maximumInterval)))
        }
        if let verbSeed {
            let slot = (max(date.timeIntervalSince(verbSeed), 0) / WorkingVerb.slotDuration).rounded(.down) + 1
            ticks.append(verbSeed.addingTimeInterval(slot * WorkingVerb.slotDuration))
        }
        return ticks.min()
    }
}
