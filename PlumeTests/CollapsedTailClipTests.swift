import AppKit
import SwiftUI
import Testing
@testable import Plume

/// A folded message's clipped last piece ends between two of its lines, at
/// every chat font size, in the user's face and the agent's.
@MainActor
struct CollapsedTailClipTests {
    /// 11 and 15 point lay a line out taller than `Typography.Style.lineHeight`,
    /// 17 and 23 point shorter.
    @Test(arguments: [11, 13, 15, 16, 17, 23] as [CGFloat])
    func theClipFallsBetweenTwoLines(size: CGFloat) {
        for (isAgentVoice, lineLimit) in [(false, UserMessageCollapse.lineLimit), (true, AgentMessageCollapse.lineLimit)] {
            let shownBottom = height(lines: lineLimit, isAgentVoice: isAgentVoice, size: size)
            let lineHeight = height(lines: 1, isAgentVoice: isAgentVoice, size: size)
            let hiddenTop = height(lines: lineLimit + 1, isAgentVoice: isAgentVoice, size: size) - lineHeight
            let clipped = height(
                of: paragraph(lines: 20, isAgentVoice: isAgentVoice)
                    .collapsedTail(ChatPiece.CollapsedTail(lineLimit: lineLimit), isAgentVoice: isAgentVoice),
                size: size
            )
            #expect(clipped >= shownBottom && clipped <= hiddenTop, "agent voice \(isAgentVoice)")
            #expect(clipped == clipped.rounded(), "agent voice \(isAgentVoice)")
        }
    }

    @Test(arguments: [11, 13, 15, 16, 17, 23] as [CGFloat], [false, true])
    func theClipFallsBetweenAListItemsLines(size: CGFloat, isAgentVoice: Bool) {
        let limit = 4
        func item(_ lines: Int) -> ListSegmentView {
            let text = (1...lines).map { "item \($0) gjpqy" }.joined(separator: "\n")
            return ListSegmentView(segment: ListSegment(items: [.init(text: text)]), isAgentVoice: isAgentVoice)
        }
        let clipped = height(
            of: item(20).collapsedTail(ChatPiece.CollapsedTail(lineLimit: limit), isAgentVoice: isAgentVoice),
            size: size
        )
        let hiddenTop = height(of: item(limit + 1), size: size) - height(of: item(1), size: size)
        #expect(clipped >= height(of: item(limit), size: size) && clipped <= hiddenTop)
    }

    @Test func aPieceWithinItsLimitKeepsItsOwnSize() {
        let short = Text("i").fixedSize()
        let tail = ChatPiece.CollapsedTail(lineLimit: 10)
        #expect(self.size(of: short.collapsedTail(tail, isAgentVoice: false)) == self.size(of: short))
    }

    @Test func anUnfoldedPieceMeasuresItsFullHeight() {
        let whole = paragraph(lines: 20, isAgentVoice: false)
        let controller = NSHostingController(rootView: whole.collapsedTail(.init(lineLimit: 10), isAgentVoice: false).frame(width: 400))
        let bounds = CGSize(width: 400, height: 10_000)
        let folded = controller.sizeThatFits(in: bounds).height
        controller.rootView = whole.collapsedTail(nil, isAgentVoice: false).frame(width: 400)
        let unfolded = controller.sizeThatFits(in: bounds).height
        let natural = NSHostingController(rootView: whole.frame(width: 400)).sizeThatFits(in: bounds).height
        #expect(folded < natural)
        #expect(unfolded == natural)
    }

    @Test func aPieceThatDrawsNothingTakesNoRoom() {
        let line = Text("One line")
        let withEmptyPiece = VStack(spacing: 0) {
            line
            EmptyView().collapsedTail(nil, isAgentVoice: false)
        }
        #expect(size(of: withEmptyPiece).height == size(of: line).height)
    }

    private func size(of view: some View) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 400, height: 10_000))
    }

    private func paragraph(lines: Int, isAgentVoice: Bool) -> MarkdownBlockView {
        let text = (1...lines).map { "item \($0) gjpqy" }.joined(separator: "\n")
        return MarkdownBlockView(block: .paragraph(text), isAgentVoice: isAgentVoice)
    }

    private func height(lines: Int, isAgentVoice: Bool, size: CGFloat) -> CGFloat {
        height(of: paragraph(lines: lines, isAgentVoice: isAgentVoice), size: size)
    }

    private func height(of view: some View, size: CGFloat) -> CGFloat {
        let theme = Theme(
            colors: EnvironmentValues().theme.colors,
            dimensions: Dimensions(bodySize: size),
            typography: Typography(bodySize: size)
        )
        let root = view.environment(\.theme, theme).frame(width: 400)
        return NSHostingController(rootView: root).sizeThatFits(in: CGSize(width: 400, height: 10_000)).height
    }
}
