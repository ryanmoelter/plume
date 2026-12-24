import Foundation

/// A ladder of gaps, each a fixed ratio of `base` rounded to a whole point.
/// At a base of 16 it reads 2, 4, 8, 12, 16, 24, 32, 48, 64, 96.
nonisolated struct SpacingScale: Equatable {
    let base: CGFloat

    init(base: CGFloat) {
        self.base = base.rounded()
    }

    var xxxs: CGFloat { step(1 / 8) }
    var xxs: CGFloat { step(1 / 4) }
    var xs: CGFloat { step(1 / 2) }
    var s: CGFloat { step(3 / 4) }
    var l: CGFloat { step(3 / 2) }
    var xl: CGFloat { step(2) }
    var xxl: CGFloat { step(3) }
    var xxxl: CGFloat { step(4) }
    var xxxxl: CGFloat { step(6) }

    private func step(_ ratio: CGFloat) -> CGFloat { (base * ratio).rounded() }
}
