import CoreGraphics
import Observation
import SwiftUI

extension EnvironmentValues {
    /// The destination width while a pane resize snapshot covers the chat.
    @Entry var paneResizeWidth: CGFloat?
}

/// The chat's measured width, which a window resize writes on every step.
///
/// A view reads `value` for the current width and `observed` to re-render
/// when it changes. `observed` tracks only the revision a write bumps when
/// it `redraws`, so a step that changes nothing the view draws never re-runs
/// the view's body.
@MainActor
@Observable
final class ChatConversationWidth {
    @ObservationIgnored private(set) var value: CGFloat
    private var revision = 0

    init(_ value: CGFloat) {
        self.value = value
    }

    var observed: CGFloat {
        _ = revision
        return value
    }

    func update(_ width: CGFloat, redraws: Bool) {
        value = width
        if redraws { revision &+= 1 }
    }
}

extension InfoPaneLayout.SideGeometry {
    /// Equal in everything the chat draws. `maxPaneWidth` only bounds a drag
    /// of the pane, which reads it at the time.
    func drawsSame(as other: Self) -> Bool {
        var lhs = self
        var rhs = other
        lhs.maxPaneWidth = 0
        rhs.maxPaneWidth = 0
        return lhs == rhs
    }
}
