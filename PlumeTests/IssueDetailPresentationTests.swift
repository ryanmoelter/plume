import AppKit
import SwiftUI
import Testing

@testable import Plume

@MainActor
struct IssueDetailPresentationTests {
    @Test func activityInterleavesCommentsAndHistoryWithSeparateIdentities() {
        let start = Date(timeIntervalSince1970: 100)
        let events = [
            LinearBrowserActivity(id: "2", author: "Lea", action: "assigned this", createdAt: start.addingTimeInterval(2)),
            LinearBrowserActivity(id: "1", author: "Pat", action: "created this", createdAt: start)
        ]
        let comment = LinearBrowserComment(id: "1", author: "Lea", body: "Taking this", createdAt: start.addingTimeInterval(1))
        let timeline = IssueActivityView.Entry.timeline(events, [comment])
        #expect(timeline.map(\.id) == ["event-1", "comment-1", "event-2"])
    }

    @Test func propertyMenusShowIconsAndCheckTheCurrentValue() {
        let icons: [IssuePropertyMenu.Icon] = [
            .workflow(.linearProgress(.half), .yellow), .workflow(.symbol("circle"), .gray),
            .priority(0), .priority(1), .priority(2), .priority(3), .priority(4),
            .person("Alex Chen"), .person(nil), .symbol("cpu"), .symbol("play.circle"),
            .symbol("triangle.lefthalf.filled"), .symbol("circle.fill", .blue)
        ]
        let choices = icons.enumerated().map { index, icon in
            IssuePropertyMenu.Choice(id: String(index), title: "Option \(index)", icon: icon)
        }
        let menu = IssuePropertyMenu(
            id: "test", title: "Property", current: choices[1], choices: choices, select: { _ in }
        ).makeMenu()
        #expect(menu.items.count == choices.count)
        for (index, item) in menu.items.enumerated() {
            #expect(item.image != nil)
            #expect(item.state == (index == 1 ? .on : .off))
            if #available(macOS 27, *) { #expect(item.preferredImageVisibility == .visible) }
        }
    }

    @Test func labelMenusCheckEveryAppliedLabel() {
        let choices = ["Bug", "Design", "macOS"].map {
            IssuePropertyMenu.Choice(id: $0, title: $0, icon: .symbol("circle.fill", .blue))
        }
        let menu = IssuePropertyMenu(
            id: "test", title: "Labels", current: choices[1], choices: choices,
            select: { _ in }, checked: ["Bug", "macOS"]
        ).makeMenu()
        #expect(menu.items.map(\.state) == [.on, .off, .on])
    }

    @Test func urgentAndStatusValuesUseTheSameGlyphsAsTheirMenus() {
        #expect(IssuePropertyMenu.Icon.priority(1).glyph?.0 == .symbol("exclamationmark.square.fill"))
        for state in [LinearStateType.completed, .canceled, .started] {
            let glyph = LinearIssueGlyph.glyph(for: state, progress: .half)
            let icon = IssuePropertyMenu.Icon.workflow(glyph, .blue)
            #expect(icon.glyph?.0 == glyph)
            #expect(icon.image?.size == NSSize(width: 16, height: 16))
        }
    }

    @Test(arguments: ["checkmark.circle.fill", "xmark.circle.fill", "exclamationmark.square.fill"])
    func filledMenuSymbolsKeepTheirCutouts(_ symbol: String) throws {
        let image = try #require(StatusGlyph.symbol(symbol).menuImage(side: 32, color: .systemBlue))
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        // The interior must include both opaque fill and a transparent stroke.
        var alpha: [CGFloat] = []
        for x in width * 3 / 8 ..< width * 5 / 8 {
            for y in height * 3 / 8 ..< height * 5 / 8 {
                if let color = bitmap.colorAt(x: x, y: y) { alpha.append(color.alphaComponent) }
            }
        }
        #expect(alpha.contains { $0 > 0.9 })
        #expect(alpha.contains { $0 < 0.1 })
    }

    @Test func datesKeepTheCalendarDayAndRejectInvalidInput() throws {
        let date = try #require(IssueDueDateButton.parse("2028-02-29"))
        #expect(IssueDueDateButton.format(date) == "2028-02-29")
        #expect(IssueDueDateButton.parse("2027-02-29") == nil)
        #expect(IssueDueDateButton.parse("2028-02-29T09:00:00Z") == nil)
    }

    @Test func markdownLinksAndBareURLsAreClickableButCodeIsLiteral() {
        let source = "[Notes](https://example.com/a) https://example.com/b. `https://example.com/c`"
        let styled = MarkdownCache.inline(IssueMarkdownView.linkingURLs(source))
        #expect(styled.runs.compactMap { $0.link?.absoluteString } == ["https://example.com/a", "https://example.com/b"])
        #expect(String(styled.characters) == "Notes https://example.com/b. https://example.com/c")
    }

    @Test func projectIconsHaveAPredictableFallback() {
        #expect(IssuePropertiesView.projectSymbol("Cpu") == "cpu")
        #expect(IssuePropertiesView.projectSymbol("unknown") == "cube")
        #expect(IssuePropertiesView.projectSymbol(nil) == "cube")
    }
}
