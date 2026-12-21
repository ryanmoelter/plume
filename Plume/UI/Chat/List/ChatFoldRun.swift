import Foundation
import SwiftUI

/// One run of neighbouring rows folding into the row that sums them up, or
/// opening back out of it, the way a Home section does (`HomeSectionReveal`).
/// Closing fades every row out, then closes the space toward the summary
/// row. Opening opens the space from the summary row, and each row fades in
/// once the opening reaches halfway through it. Pure geometry: the list
/// applies `frames` to its rows.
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
        /// The opacity the row starts at.
        fileprivate var opacity: CGFloat = 1
        /// What the row drew as the run began, less what the run draws
        /// there. It runs out as the space moves, so nothing jumps.
        fileprivate var leftover = Frame(height: 0, contentTop: 0, opacity: 0)

        var visible: CGFloat { max(gap + height - hidden, 0) }
    }

    #if DEBUG
    static let speedDefaultsKey = "PlumeFoldSpeed"
    /// What fraction of full speed folds run at, from Settings ▸ Debug.
    static var speed: Double {
        let speed = UserDefaults.standard.double(forKey: speedDefaultsKey)
        return speed > 0 ? speed : 1
    }
    #else
    static var speed: Double { 1 }
    #endif

    let edge: Edge
    let isOpening: Bool
    var rows: [Row]
    /// How much of the run's space is closed as it starts, from 0 to 1. It is
    /// past 0 or short of 1 when the reader toggles mid-fold.
    private let startClosed: CGFloat
    /// How long the space takes to open or close, at full speed.
    let spaceDuration: TimeInterval
    /// How long the rows take to fade out before the space closes.
    let fadeDuration: TimeInterval
    /// The whole run at full speed.
    let duration: TimeInterval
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
    /// When each row starts to fade in, for an opening run.
    private var fadeIns: [TimeInterval] = []

    /// `count` is how many rows the whole fold moves, which sets its pace.
    init(edge: Edge, isOpening: Bool, rows: [Row], count: Int, drawn: [Frame?]) {
        self.edge = isOpening ? .above : edge
        self.isOpening = isOpening
        self.rows = rows
        let total = rows.reduce(0) { $0 + $1.visible }
        let shown = zip(rows, drawn).reduce(0) { $0 + min($1.1?.height ?? 0, $1.0.visible) }
        startClosed = total > 0 ? min(max(1 - shown / total, 0), 1) : (isOpening ? 1 : 0)
        for (index, frame) in drawn.enumerated() {
            self.rows[index].opacity = frame?.opacity ?? 0
        }
        if isOpening {
            spaceDuration = HomeSectionReveal.expandDuration(count: count)
            fadeDuration = 0
            var top: CGFloat = 0
            for row in rows {
                fadeIns.append(Self.time(opening: top + row.visible / 2, of: total, from: startClosed, in: spaceDuration))
                top += row.visible
            }
            duration = max(spaceDuration, (fadeIns.max() ?? 0) + HomeSectionReveal.rowFadeDuration)
        } else {
            spaceDuration = HomeSectionReveal.collapseDuration(count: count)
            fadeDuration = HomeSectionReveal.collapseFadeDuration
            duration = fadeDuration + spaceDuration
        }
        for (index, (frame, drawn)) in zip(frames, drawn).enumerated() {
            self.rows[index].leftover = drawn.map {
                Frame(height: $0.height - frame.height, contentTop: $0.contentTop - frame.contentTop, opacity: 0)
            } ?? Frame(height: -frame.height, contentTop: 0, opacity: 0)
        }
    }

    /// When an opening from `closed` has opened `point` of `total`.
    private static func time(opening point: CGFloat, of total: CGFloat, from closed: CGFloat, in duration: TimeInterval) -> TimeInterval {
        guard total > 0, closed > 0 else { return 0 }
        let needed = (point / total - (1 - closed)) / closed
        guard needed > 0 else { return 0 }
        return HomeSectionReveal.time(reaching: Double(needed) * HomeSectionReveal.springEnd, duration: duration)
    }

    private var time: TimeInterval { Double(elapsed) * duration }

    /// How far the space has moved, from 0 to 1.
    private var spaceProgress: CGFloat {
        CGFloat(HomeSectionReveal.springProgress((time - fadeDuration) / spaceDuration))
    }

    var visibleHeight: CGFloat { rows.reduce(0) { $0 + $1.visible } }

    /// How much of the run's space is closed, from 0 to 1.
    var closed: CGFloat {
        isOpening ? startClosed * (1 - spaceProgress) : startClosed + (1 - startClosed) * spaceProgress
    }

    private var closedHeight: CGFloat {
        let total = visibleHeight
        return min(max(total * closed + lag * (1 - spaceProgress), 0), total)
    }

    var frames: [Frame] {
        let total = visibleHeight
        let closedHeight = closedHeight
        let remaining = 1 - spaceProgress
        let fadeOut = 1 - CGFloat(UnitCurve.easeIn.value(at: min(max(time / fadeDuration, 0), 1)))
        var top: CGFloat = 0
        return rows.enumerated().map { index, row in
            let visible = row.visible
            defer { top += visible }
            // The rows hold still against the summary row, and the space
            // opens or closes on the far side.
            let height = edge == .above
                ? min(max(total - closedHeight - top, 0), visible)
                : min(max(top + visible - closedHeight, 0), visible)
            let cut = row.hidden + (edge == .below ? visible - height : 0)
            let opacity: CGFloat = if isOpening {
                row.opacity + (1 - row.opacity) * CGFloat(HomeSectionReveal.springProgress(
                    (time - fadeIns[index]) / HomeSectionReveal.rowFadeDuration
                ))
            } else {
                row.opacity * fadeOut
            }
            return Frame(
                height: max(height + row.leftover.height * remaining, 0),
                contentTop: row.gap - cut + row.leftover.contentTop * remaining,
                opacity: min(max(opacity, 0), 1)
            )
        }
    }

    /// Takes in a row's real height, keeping the space the run draws.
    mutating func measured(_ height: CGFloat, for id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].height != height else { return }
        let before = (visible: visibleHeight, closed: closedHeight)
        rows[index].height = height
        let remaining = 1 - spaceProgress
        guard remaining > 0.05 else { return }
        lag = (before.closed + visibleHeight - before.visible - visibleHeight * closed) / remaining
    }
}
