import Testing
@testable import Plume

/// A change between two status symbols replaces the symbol in place; a dot,
/// the working ellipsis or a blank are distinct values that crossfade.
@MainActor
struct StatusBadgeGlyphTests {
    private func glyph(_ status: TaskStatus, unread: Bool = false, resting: Bool = false) -> StatusBadge.Glyph {
        StatusBadge.glyph(status: status, isUnread: unread, showsRestingGlyph: resting)
    }

    @Test func statusesDrawSymbols() {
        #expect(glyph(.done).isSymbol)
        #expect(glyph(.error).isSymbol)
        #expect(glyph(.drafted).isSymbol)
        #expect(glyph(.questionAsked).isSymbol)
        #expect(glyph(.notStarted, resting: true).isSymbol)
    }

    @Test func nonSymbolsAreDistinct() {
        let glyphs = [glyph(.working), glyph(.done, unread: true), glyph(.awaitingReply, resting: true), glyph(.awaitingReply)]
        #expect(glyphs.allSatisfy { !$0.isSymbol })
        #expect(Set(glyphs).count == glyphs.count)
    }

    @Test func unreadWinsOverEveryStatusButDelegatedWork() {
        for status in TaskStatus.allCases {
            let glyph = StatusBadge.glyph(status: status, isUnread: true, showsRestingGlyph: false)
            #expect((glyph == .unreadDot) == !status.hidesUnread, "\(status)")
        }
        #expect(TaskStatus.allCases.filter(\.hidesUnread) == [.waitingOnSubagents, .waitingOnBackgroundTasks])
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
