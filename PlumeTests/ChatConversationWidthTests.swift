import CoreGraphics
import Observation
import Testing
@testable import Plume

@MainActor
struct ChatConversationWidthTests {
    @Test func aWriteThatDoesNotRedrawLeavesObserversAlone() {
        let width = ChatConversationWidth(800)
        let changes = ChangeCount()
        observe(width, into: changes)

        width.update(900, redraws: false)
        #expect(changes.value == 0)
        #expect(width.value == 900)

        width.update(1000, redraws: true)
        #expect(changes.value == 1)
        #expect(width.observed == 1000)
    }

    @Test func geometriesThatDifferOnlyInMaxPaneWidthDrawTheSame() {
        let base = geometry()
        var wider = base
        wider.maxPaneWidth += 120
        #expect(base.drawsSame(as: wider))

        var moved = base
        moved.chatTrailingReserve += 1
        #expect(!base.drawsSame(as: moved))
    }

    /// `withObservationTracking` calls `onChange` synchronously, on the
    /// writing thread.
    private final class ChangeCount: @unchecked Sendable {
        var value = 0
    }

    private func observe(_ width: ChatConversationWidth, into changes: ChangeCount) {
        withObservationTracking {
            _ = width.observed
        } onChange: {
            changes.value += 1
        }
    }

    private func geometry() -> InfoPaneLayout.SideGeometry {
        InfoPaneLayout.SideGeometry(
            fitsBeside: true,
            isPinned: true,
            paneWidth: 300,
            maxPaneWidth: 400,
            trailingInset: 10,
            chatTrailingReserve: 310,
            chatTopInset: 0
        )
    }
}
