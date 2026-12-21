import Foundation

/// How the rows of a turn or a group fold into the row that sums them up.
/// Opening plays the same motion backwards.
enum ChatFoldStyle: String, CaseIterable {
    /// The rows move as one sheet toward the summary row and disappear at
    /// its edge, the nearest first.
    case slide
    /// Every row closes at once, fading.
    case gather
    /// The rows fade where they are, then the empty space closes.
    case fade
    /// `slide`, but always toward the row above the fold: at a turn's end
    /// that is the user's message rather than the summary row.
    case intoRowAbove

    static let standard = ChatFoldStyle.slide

    #if DEBUG
    static let defaultsKey = "PlumeFoldStyle"
    static let speedDefaultsKey = "PlumeFoldSpeed"
    static var current: ChatFoldStyle {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(ChatFoldStyle.init(rawValue:)) ?? standard
    }
    /// What fraction of full speed folds run at.
    static var speed: Double {
        let speed = UserDefaults.standard.double(forKey: speedDefaultsKey)
        return speed > 0 ? speed : 1
    }
    #else
    static var current: ChatFoldStyle { standard }
    static var speed: Double { 1 }
    #endif

    /// How much of the fold passes before its space starts to close.
    var closingStart: CGFloat { self == .fade ? 0.35 : 0 }
}

/// One run of neighbouring rows on its way into the row that sums them up,
/// or back out of it. Pure geometry: the list applies `frames` to its rows.
struct ChatFoldRun {
    /// Which side of the run the row it folds into sits on.
    enum Edge { case above, below }

    /// How a row is drawn, with the gap above it part of its height.
    struct Frame: Equatable {
        var height: CGFloat
        /// Where the row's content starts, from the top of its frame.
        /// Negative where the frame cuts the content's top off.
        var contentTop: CGFloat
        var opacity: CGFloat
    }

    struct Row {
        let id: String
        var gap: CGFloat
        /// The content's height when open.
        var height: CGFloat
        /// How much of the row's top left at once, out of the reader's sight.
        var hidden: CGFloat = 0
        /// What the row drew as the run began, less what the style draws
        /// there. It runs out as the run goes on, so nothing jumps.
        fileprivate var leftover = Frame(height: 0, contentTop: 0, opacity: 0)

        var visible: CGFloat { max(gap + height - hidden, 0) }
    }

    let style: ChatFoldStyle
    let edge: Edge
    let isOpening: Bool
    var rows: [Row]
    /// How far closed the run starts, from 0 to 1. It is past 0 or short of
    /// 1 when the reader toggles mid-fold.
    let start: CGFloat
    /// How much of the run's time has passed, from 0 to 1.
    var elapsed: CGFloat = 0
    /// The summary row below the run, and the gap drawn above it at the start.
    var summary: (id: String, gap: CGFloat)?
    /// Rows opening along with the run but out of sight, which take their
    /// place once it is open.
    var waiting: [String] = []
    /// Extra closed height, from rows that measured other than their
    /// estimate as they opened.
    private var lag: CGFloat = 0

    init(style: ChatFoldStyle, edge: Edge, isOpening: Bool, rows: [Row], start: CGFloat, drawn: [Frame?]) {
        self.style = style
        self.edge = style == .intoRowAbove ? .above : edge
        self.isOpening = isOpening
        self.rows = rows
        self.start = start
        for (index, (frame, drawn)) in zip(frames, drawn).enumerated() {
            self.rows[index].leftover = drawn.map {
                Frame(
                    height: $0.height - frame.height,
                    contentTop: $0.contentTop - frame.contentTop,
                    opacity: $0.opacity - frame.opacity
                )
            } ?? Frame(height: -frame.height, contentTop: 0, opacity: 0)
        }
    }

    var position: CGFloat { start + ((isOpening ? 0 : 1) - start) * elapsed }
    var visibleHeight: CGFloat { rows.reduce(0) { $0 + $1.visible } }

    /// How much of the run's space is closed, from 0 to 1.
    var closed: CGFloat {
        ChatListAnimator.easeInOut(max(position - style.closingStart, 0) / (1 - style.closingStart))
    }

    private var remaining: CGFloat { 1 - ChatListAnimator.easeInOut(elapsed) }

    private var closedHeight: CGFloat {
        let total = visibleHeight
        return min(max(total * closed + lag * remaining, 0), total)
    }

    var frames: [Frame] {
        let total = visibleHeight
        let closed = closed
        let closedHeight = closedHeight
        let remaining = remaining
        var top: CGFloat = 0
        return rows.map { row in
            let visible = row.visible
            defer { top += visible }
            let height: CGFloat = if style == .gather {
                visible * (1 - closed)
            } else if edge == .above {
                min(max(top + visible - closedHeight, 0), visible)
            } else {
                min(max(total - closedHeight - top, 0), visible)
            }
            let cut = row.hidden + (edge == .above ? visible - height : 0)
            let opacity = opacity(centeredAt: total > 0 ? (top + visible / 2) / total : 0)
            return Frame(
                height: max(height + row.leftover.height * remaining, 0),
                contentTop: row.gap - cut + row.leftover.contentTop * remaining,
                opacity: min(max(opacity + row.leftover.opacity * remaining, 0), 1)
            )
        }
    }

    private func opacity(centeredAt place: CGFloat) -> CGFloat {
        switch style {
        case .slide, .intoRowAbove:
            return 1
        case .gather:
            return 1 - closed
        case .fade:
            let distance = edge == .above ? place : 1 - place
            let faded = min(position / style.closingStart, 1)
            return 1 - min(max((faded - (1 - distance) / 2) * 2, 0), 1)
        }
    }

    /// Takes in a row's real height, keeping the space the run draws.
    mutating func measured(_ height: CGFloat, for id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].height != height else { return }
        let before = (visible: visibleHeight, closed: closedHeight)
        rows[index].height = height
        guard remaining > 0.05 else { return }
        lag = (before.closed + visibleHeight - before.visible - visibleHeight * closed) / remaining
    }
}
