import Testing

@testable import Plume

/// A chat surface mounts its rows, then the composer, then the info pane,
/// then the minimap, one per frame; it is ready to reveal from the info pane
/// on, and each stage keeps what the earlier ones mounted.
@MainActor
struct ChatSurfaceStageTests {
    @Test func stagesRunInOrderAndEnd() {
        var order: [ChatSurfaceStage] = [.rows]
        while let next = order.last?.next { order.append(next) }
        #expect(order == [.rows, .composer, .infoPane, .minimap])
    }

    @Test func readyOnceTheInfoPaneMounts() {
        #expect(ChatSurfaceStage.allCases.filter(\.isReadyToReveal) == [.infoPane, .minimap])
        #expect(!ChatSurfaceStage.rows.mountsComposer)
        #expect(ChatSurfaceStage.minimap.mountsComposer && ChatSurfaceStage.minimap.mountsInfoPane)
        #expect(!ChatSurfaceStage.infoPane.mountsMinimap)
    }

    @Test func mountCallsEachLaterStageOnce() async {
        let seen = await withCheckedContinuation { continuation in
            var seen: [ChatSurfaceStage] = []
            ChatSurfaceStage.mount(after: .rows) { stage in
                seen.append(stage)
                if stage == .minimap { continuation.resume(returning: seen) }
            }
        }
        #expect(seen == [.composer, .infoPane, .minimap])
    }
}
