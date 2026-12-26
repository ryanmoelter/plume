import Foundation

/// A first guess at a piece's height, used only until it measures.
///
/// Crude on purpose: it decides where an unrealized item sits until it is
/// realized, nothing more. Nothing here reads a layout result.
enum ChatPieceEstimate {
    static func height(of piece: ChatPiece, width: CGFloat) -> CGFloat {
        let base: CGFloat = switch piece.content {
        case let .markdown(block, _):
            height(of: block, width: width)
        case let .codeSegment(segment):
            lines(in: segment.code) * 17 + 56
        case let .listSegment(segment):
            CGFloat(segment.items.count) * 24
        case .thinking, .toolCall, .injected, .slashCommandPrompt, .working, .waitingOnSubagents, .agentMessageToggle,
             .userMessageToggle:
            27
        case .turnToggle, .turnGroup:
            27
        case let .turnSummary(bullets):
            CGFloat(bullets.count) * 18
        case .notice:
            30
        case .agentPeer:
            40
        case .image:
            200
        case let .imageGroup(group):
            group.isFolded
                ? ChatImageGroupFrames(sizes: group.images.map { _ in nil }, width: width).foldedHeight
                : CGFloat(group.images.count) * 200
        }
        let clipped = piece.collapsedTail?.lineLimit.map { min(base, CGFloat($0) * 22) } ?? base
        return max(1, clipped) + (piece.wash == .none ? 0 : 20)
    }

    private static func height(of block: MarkdownBlock, width: CGFloat) -> CGFloat {
        switch block {
        case let .paragraph(text): prose(text, width: width)
        case .heading: 32
        case let .list(items): CGFloat(items.count) * 24
        case let .codeBlock(_, code): lines(in: code) * 17 + 56
        case let .quote(text, _): prose(text, width: width)
        case let .table(_, _, rows): CGFloat(rows.count + 1) * 26
        case .rule: 20
        case let .media(items):
            items.map { min($0.height ?? 240, MarkdownMedia.defaultMaxHeight) + 8 }.reduce(0, +)
        case let .details(_, blocks, isOpen):
            32 + (isOpen ? blocks.map { height(of: $0, width: width) + 12 }.reduce(0, +) : 0)
        }
    }

    private static func prose(_ text: String, width: CGFloat) -> CGFloat {
        let charactersPerLine = max(20, width / 7)
        let lines = ceil(CGFloat(text.count) / charactersPerLine)
        return max(1, lines) * 22
    }

    private static func lines(in text: String) -> CGFloat {
        CGFloat(text.count(where: { $0 == "\n" }) + 1)
    }
}
