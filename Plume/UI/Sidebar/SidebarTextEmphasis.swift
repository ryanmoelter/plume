import SwiftUI

extension Emphasis {
    /// Dimmed text reads at full strength while the pointer raises it. Levels
    /// that aren't text stay as they are.
    func raised(_ isRaised: Bool) -> Emphasis {
        guard isRaised else { return self }
        return switch self {
        case .secondary, .subtle: .primary
        case .primary, .disabled, .divider, .backgroundTint: self
        }
    }
}

extension EnvironmentValues {
    /// Whether the pointer is over the sidebar agent group this view is in.
    @Entry var raisesSidebarText = false
}

private struct SidebarEmphasisModifier: ViewModifier {
    let emphasis: Emphasis
    @Environment(\.raisesSidebarText) private var isRaised

    func body(content: Content) -> some View {
        content.emphasis(emphasis.raised(isRaised))
    }
}

extension View {
    /// `emphasis(_:)` for the text of a sidebar line, which its agent group's
    /// hover raises.
    func sidebarEmphasis(_ emphasis: Emphasis) -> some View {
        modifier(SidebarEmphasisModifier(emphasis: emphasis))
    }
}
