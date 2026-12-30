import SwiftUI

/// One line saying what a turn is doing: a glyph, text that wipes as it
/// changes, and a clock after it. The turn's toggle row and the working
/// indicator both draw it, so the two read alike.
///
/// The text stays one `FadeWipeText` whatever the caption shows, so a turn
/// finishing wipes its activity to "Worked for …" rather than swapping rows.
/// The trailing text wipes with the caption, since the two change together.
/// The clock stays outside the wipe, so its ticks never start one, and the
/// wipe's width follows the text, so the clock rides right after it.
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
    /// The text a row this one took over from showed, which the caption
    /// wipes from as it appears.
    var wipesFrom: String?

    /// The glyph's room is part of the wiped line, so a glyph coming or
    /// going moves the text inside the wipe rather than sliding it; the
    /// glyph itself fades over that room. The clock eases out of the line,
    /// so what follows slides over with it. Both keep drawing what they
    /// last showed until they are gone.
    @State private var glyphPresence: Double
    @State private var shownGlyph: Glyph
    @State private var clockPresence: Double
    @State private var shownClockStart: Date?
    /// The clock's width, eased when the figure changes length.
    @State private var clockWidth: CGFloat = 0

    private static var clockResize: Animation { .easeOut(duration: 0.25) }

    init(
        glyph: Glyph,
        caption: Caption,
        wipeKey: AnyHashable? = nil,
        clockStart: Date? = nil,
        verbSeed: Date? = nil,
        trailing: String? = nil,
        wipesFrom: String? = nil
    ) {
        self.glyph = glyph
        self.caption = caption
        self.wipeKey = wipeKey
        self.clockStart = clockStart
        self.verbSeed = verbSeed
        self.trailing = trailing
        self.wipesFrom = wipesFrom
        _glyphPresence = State(initialValue: glyph == .none ? 0 : 1)
        _shownGlyph = State(initialValue: glyph)
        _clockPresence = State(initialValue: clockStart == nil ? 0 : 1)
        _shownClockStart = State(initialValue: clockStart)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Ticks only while something in it changes with time. The digits
            // change without an animation on purpose: animating a `Text` on
            // every tick kept an interpolation running most of the time and
            // cost a measurable share of the main thread.
            TimelineView(ChatActivitySchedule(clockStart: clockStart, verbSeed: caption == .verb ? verbSeed : nil)) { context in
                HStack(spacing: 0) {
                    FadeWipeText(
                        Line(glyph: glyph, text: text(at: context.date), trailing: trailing),
                        from: wipesFrom.map { Line(glyph: glyph, text: $0) },
                        key: wipeKey,
                        width: .follows
                    ) { line in
                        Self.line(line)
                    }
                    CaptionPresenceSlot(presence: clockPresence, width: clockWidth) {
                        if let start = clockStart ?? shownClockStart {
                            Text(ElapsedTime.formatted(context.date.timeIntervalSince(start)))
                                .padding(.leading, Spacing.xxs)
                                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                                    // A figure gaining a digit slides what follows over rather than pushing it.
                                    if clockWidth > 0, clockPresence > 0 {
                                        withAnimation(Self.clockResize) { clockWidth = width }
                                    } else {
                                        clockWidth = width
                                    }
                                }
                        }
                    }
                    .opacity(clockPresence)
                    .clipped()
                }
                .emphasis(.secondary)
            }
        }
        .overlay(alignment: .leading) {
            glyphView(glyph == .none ? shownGlyph : glyph)
                .opacity(glyphPresence)
        }
        .font(typography.caption.font)
        .monospacedDigit()
        // A turn finishing drops the glyph and the clock as its text wipes.
        .onChange(of: glyph) { _, new in
            if new != .none { shownGlyph = new }
            withAnimation(FadeWipeText<Line, Text>.wipe) {
                glyphPresence = new == .none ? 0 : 1
            } completion: {
                if glyphPresence == 0 { shownGlyph = .none }
            }
        }
        .onChange(of: clockStart) { _, new in
            if let new { shownClockStart = new }
            withAnimation(FadeWipeText<Line, Text>.wipe) {
                clockPresence = new == nil ? 0 : 1
            } completion: {
                if clockPresence == 0 { shownClockStart = nil }
            }
        }
    }

    @ViewBuilder
    private func glyphView(_ glyph: Glyph) -> some View {
        switch glyph {
        case .none:
            EmptyView()
        case .ellipsis:
            WorkingEllipsis(color: colors.activity)
        case .subagents:
            Image(systemName: StatusSymbol.subagents.filled)
                .foregroundStyle(colors.activity)
        }
    }

    private struct Line: Equatable {
        var glyph: Glyph
        var text: String
        var trailing: String?
    }

    private static func line(_ line: Line) -> some View {
        HStack(spacing: Spacing.xxs) {
            if let symbol = line.glyph.symbol {
                Image(systemName: symbol).hidden().padding(.trailing, Spacing.xxxs)
            }
            Text(line.text).lineLimit(1)
            if let trailing = line.trailing {
                Text(trailing)
                    .fixedSize()
                    .emphasis(.subtle)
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

private extension ChatActivityCaption.Glyph {
    /// The symbol whose room the glyph takes in the line.
    var symbol: String? {
        switch self {
        case .none: nil
        case .ellipsis: "ellipsis"
        case .subagents: StatusSymbol.subagents.filled
        }
    }
}

/// Lays its content out at its own width and reports `presence` of that
/// width, or of `width` when it is positive. Animating either re-lays the
/// line every frame, so what follows the slot moves with it.
private struct CaptionPresenceSlot: Layout {
    var presence: Double
    var width: CGFloat = 0

    var animatableData: AnimatablePair<Double, CGFloat> {
        get { AnimatablePair(presence, width) }
        set { (presence, width) = (newValue.first, newValue.second) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(.unspecified) else { return .zero }
        return CGSize(width: (width > 0 ? width : size.width) * presence, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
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
