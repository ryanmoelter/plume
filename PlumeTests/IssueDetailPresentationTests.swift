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
            .person("Alex Chen"), .person(nil)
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

    @Test func projectIconsHaveAPredictableFallback() {
        #expect(IssuePropertiesView.projectSymbol("Cpu") == "cpu")
        #expect(IssuePropertiesView.projectSymbol("unknown") == "cube")
        #expect(IssuePropertiesView.projectSymbol(nil) == "cube")
    }
}
