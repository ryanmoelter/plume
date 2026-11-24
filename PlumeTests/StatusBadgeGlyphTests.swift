import Testing
@testable import Plume

/// A change between two status symbols keeps one transition slot, so the
/// symbol replaces in place; a dot, the working ellipsis or a blank each
/// take their own slot and crossfade.
@MainActor
struct StatusBadgeGlyphTests {
    private func slot(_ status: TaskStatus, unread: Bool = false, resting: Bool = false) -> AnyHashable {
        StatusBadge.glyph(status: status, isUnread: unread, showsRestingGlyph: resting).transitionSlot
    }

    @Test func symbolsShareASlot() {
        #expect(slot(.done) == slot(.error))
        #expect(slot(.drafted) == slot(.questionAsked))
        #expect(slot(.notStarted, resting: true) == slot(.done))
    }

    @Test func nonSymbolsTakeTheirOwnSlots() {
        let slots: [AnyHashable] = [
            slot(.done), slot(.working), slot(.done, unread: true), slot(.awaitingReply, resting: true), slot(.awaitingReply),
        ]
        #expect(Set(slots).count == slots.count)
    }

    @Test func unreadWinsOverEveryStatus() {
        for status in TaskStatus.allCases {
            #expect(StatusBadge.glyph(status: status, isUnread: true, showsRestingGlyph: false) == .unreadDot)
        }
    }

    @Test func onlyRestingStatesGoBlank() {
        for status in TaskStatus.allCases {
            for resting in [false, true] {
                #expect(
                    StatusBadge.isBlank(status: status, isUnread: false, showsRestingGlyph: resting)
                        == (!resting && (status == .notStarted || status == .awaitingReply))
                )
            }
        }
    }
}
