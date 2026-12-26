import AppKit
import Testing
@testable import Plume

/// The symbol vocabulary is shared across the sidebar, the chat, the minimap
/// and the composer, so a name that does not resolve would silently draw
/// nothing in four places at once.
struct StatusSymbolTests {
    @Test func everySymbolExistsInBothForms() {
        for symbol in StatusSymbol.allCases {
            #expect(
                NSImage(systemSymbolName: symbol.name, accessibilityDescription: nil) != nil,
                "\(symbol).name is not a system symbol: \(symbol.name)"
            )
            #expect(
                NSImage(systemSymbolName: symbol.filled, accessibilityDescription: nil) != nil,
                "\(symbol).filled is not a system symbol: \(symbol.filled)"
            )
        }
    }

    /// Two concepts sharing a glyph makes the badge ambiguous — `hand.raised`
    /// meaning both "wants permission" and "was interrupted" is what this
    /// vocabulary exists to prevent.
    @Test func noTwoConceptsShareAGlyph() {
        let names = StatusSymbol.allCases.map(\.name)
        #expect(Set(names).count == names.count, "\(names)")
    }

    @Test func aQuotaAlertHasItsOwnGlyph() {
        let name = InjectedContent.sideSessionEvent(.init(kind: .quotaAlert, text: "")).markerSymbol
        #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil)
        #expect(!StatusSymbol.allCases.map(\.name).contains(name))
        #expect(!name.hasPrefix("gauge"))
    }

    /// Some symbols are strokes with nothing to fill, so `filled` returns them
    /// unchanged rather than naming a symbol that does not exist — which would
    /// draw nothing at all.
    @Test func aSymbolWithNoFillVariantStandsAsItself() {
        #expect(StatusSymbol.awaitingReply.filled == StatusSymbol.awaitingReply.name)
        #expect(StatusSymbol.notStarted.filled == StatusSymbol.notStarted.name)
        #expect(StatusSymbol.draft.filled == StatusSymbol.draft.name)
        #expect(StatusSymbol.remoteControl.filled == StatusSymbol.remoteControl.name)
        #expect(StatusSymbol.backgroundTasks.filled == StatusSymbol.backgroundTasks.name)
    }

    @Test func aMonitorHasItsOwnGlyph() {
        #expect(StatusSymbol.monitor.name == "binoculars")
        #expect(StatusSymbol.monitor.filled == "binoculars.fill")
        #expect(BackgroundTaskTracker.Kind.monitor.symbol == .monitor)
        #expect(BackgroundTaskTracker.Kind.backgroundCommand.symbol == .backgroundTasks)
        #expect(BackgroundTaskTracker.Kind.workflow.symbol == .backgroundTasks)
    }
}
