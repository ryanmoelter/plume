import Foundation

/// The order a chat surface mounts in, one stage per committed frame, so no
/// frame builds two of them. The surface is ready to reveal once its info
/// pane has mounted, since the pane moves with the chat; the minimap fades
/// in after.
enum ChatSurfaceStage: Int, Comparable, CaseIterable {
    case rows
    case composer
    case infoPane
    case minimap

    var next: ChatSurfaceStage? { Self(rawValue: rawValue + 1) }

    var mountsComposer: Bool { self >= .composer }
    var mountsInfoPane: Bool { self >= .infoPane }
    var mountsMinimap: Bool { self >= .minimap }
    var isReadyToReveal: Bool { mountsInfoPane }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Calls `apply` with each stage after `stage`, one per committed frame.
    @MainActor
    static func mount(after stage: ChatSurfaceStage, _ apply: @escaping @MainActor (ChatSurfaceStage) -> Void) {
        guard let next = stage.next else { return }
        AfterCommit.perform {
            apply(next)
            mount(after: next, apply)
        }
    }
}
