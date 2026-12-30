import AppKit
import Testing
@testable import Plume

/// Rows lay out at the list's width up to `Dimensions.bleedRowWidth`, and
/// center in anything wider. During a live resize only the rows on screen
/// lay out again at a new width; the rest catch up when the resize ends.
@MainActor
struct ChatListResizeTests {
    private let viewportHeight: CGFloat = 600

    @Test func aRowLaysOutAtTheBleedRowWidthAndCentersInAWiderList() throws {
        let cap = Dimensions(bodySize: AppSettings.defaultChatFontSize).bleedRowWidth
        let (controller, window) = makeList(width: cap + 200)
        defer { close(controller, window) }
        let frame = try #require(controller.hostFrame(of: "m/0"))
        #expect(frame.width == cap)
        #expect(frame.minX == 100)

        let realizations = controller.realizations
        let height = controller.displayHeight(of: "m/0")
        resize(window, controller, to: cap + 400)
        let wider = try #require(controller.hostFrame(of: "m/0"))
        #expect(wider.width == cap)
        #expect(wider.minX == 200)
        #expect(controller.displayHeight(of: "m/0") == height)
        #expect(controller.realizations == realizations)
    }

    @Test func aLiveResizeLaysOutOnlyTheRowsOnScreen() throws {
        let (controller, window) = makeList(width: 400)
        defer { close(controller, window) }
        let below = try #require(controller.realizedIDs.first { id in
            (controller.hostFrame(of: id)?.minY ?? 0) > viewportHeight
        })

        controller.liveResizeOverride = true
        resize(window, controller, to: 300)
        #expect(controller.hostFrame(of: "m/0")?.width == 300)
        #expect(controller.hostFrame(of: below)?.width == 400)

        controller.liveResizeOverride = false
        layOut(controller)
        #expect(controller.hostFrame(of: below)?.width == 300)
    }

    @Test func aLiveResizeEndsWithTheSameHeightsAsAPlainOne() throws {
        let (live, liveWindow) = makeList(width: 400)
        defer { close(live, liveWindow) }
        let (plain, plainWindow) = makeList(width: 400)
        defer { close(plain, plainWindow) }

        live.liveResizeOverride = true
        for width in stride(from: 390, through: 260, by: -10) {
            resize(liveWindow, live, to: CGFloat(width))
        }
        live.liveResizeOverride = false
        layOut(live)
        resize(plainWindow, plain, to: 260)

        #expect(live.realizedIDs == plain.realizedIDs)
        for id in plain.realizedIDs {
            #expect(live.displayHeight(of: id) == plain.displayHeight(of: id), "\(id)")
        }
    }

    @Test func narrowingAChatAtTheBottomBuildsOnlyRowsItEndsUpShowing() {
        let (controller, window) = makeList(width: 800, scrollsToTop: false)
        defer { close(controller, window) }
        let before = Set(controller.realizedIDs)
        let realizations = controller.realizations

        resize(window, controller, to: 300)

        #expect(controller.realizations - realizations == Set(controller.realizedIDs).subtracting(before).count)
        let clip = controller.scrollView.contentView
        #expect(abs(clip.bounds.maxY - controller.documentView.frame.height) < 1)
    }

    @Test func aCoveredResizeLaysOutTheNewColumnAndClearsTheComposer() throws {
        let (controller, window) = makeList(width: 800, scrollsToTop: false)
        defer { close(controller, window) }
        controller.reducesMotionOverride = false
        controller.update(ChatListInputs(pieces: pieces, sideReserve: 290, animate: false))
        layOut(controller)

        let width: CGFloat = 360
        let composerHeight: CGFloat = 160
        controller.update(ChatListInputs(pieces: pieces, animateInsets: false, trailingInset: composerHeight))
        resize(window, controller, to: width)

        let last = try #require(controller.layoutFrame(of: "m/199"))
        #expect(controller.hostFrame(of: "m/199")?.width == width)
        #expect(abs(controller.scrollView.contentView.bounds.maxY - last.maxY - composerHeight) < 1)
        let layer = try #require(controller.documentView.layer)
        #expect(layer.animationKeys()?.contains { $0.hasPrefix("plume.columnSlide.") } != true)
    }

    private var pieces: [ChatPiece] {
        (0..<200).map { index in
            ChatPiece(
                id: "m/\(index)", messageID: "m", role: .assistant,
                content: .markdown(.paragraph("Paragraph \(index) of a reply long enough to wrap onto a second line in a narrow list."), index: index),
                wash: .none
            )
        }
    }

    /// Enough rows that one end of the list is out of the realized window
    /// while the other shows.
    private func makeList(width: CGFloat, scrollsToTop: Bool = true) -> (ChatListController, NSWindow) {
        let controller = ChatListController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: viewportHeight),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = controller.scrollView
        controller.update(ChatListInputs(pieces: pieces, animate: false))
        layOut(controller)
        if scrollsToTop {
            let clip = controller.scrollView.contentView
            clip.scroll(to: .zero)
            controller.scrollView.reflectScrolledClipView(clip)
            layOut(controller)
        }
        return (controller, window)
    }

    private func resize(_ window: NSWindow, _ controller: ChatListController, to width: CGFloat) {
        window.setContentSize(NSSize(width: width, height: viewportHeight))
        layOut(controller)
    }

    private func close(_ controller: ChatListController, _ window: NSWindow) {
        controller.tearDown()
        window.close()
    }

    /// An offscreen window runs no layout of its own.
    private func layOut(_ controller: ChatListController) {
        for _ in 0..<2 {
            controller.documentView.needsLayout = true
            controller.documentView.layoutSubtreeIfNeeded()
        }
    }
}
