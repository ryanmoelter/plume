import Foundation
import Testing
@testable import Plume

/// The gap between two chat rows follows what the rows are: a run of
/// one-line rows sits tightest, the agent's text a block's gap apart and a
/// section's gap from such a run, and a change of speaker takes the full gap,
/// wherever the transcript splits messages.
@MainActor
struct ChatBlockSpacingTests {
    private let dimensions = Dimensions(bodySize: 13)

    private func toolCall(id: String = "1") -> ChatBlock {
        .toolCall(ToolCall(id: id, name: "Read", summary: ToolCallSummary(name: "Read", detail: "a file"), input: .json("{}")))
    }

    private func message(id: String, role: ChatMessage.Role, blocks: [ChatBlock]) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: blocks, timestamp: nil)
    }

    @Test func callsAndThinkingJoinTheRunAndProseDoesNot() {
        #expect(ChatBlockSpacing.kind(of: toolCall()) == .toolCall)
        #expect(ChatBlockSpacing.kind(of: .thinking("hm")) == .toolCall)
        #expect(ChatBlockSpacing.kind(of: .markdown("hi")) == .other)
    }

    @Test func firstAndLastRenderedKindReadTheEndsOfAMessage() {
        let allCalls = message(id: "a", role: .assistant, blocks: [toolCall(id: "1"), toolCall(id: "2")])
        #expect(ChatBlockSpacing.firstRenderedKind(allCalls.blocks) == .toolCall)
        #expect(ChatBlockSpacing.lastRenderedKind(allCalls.blocks) == .toolCall)

        let callThenProse = message(id: "b", role: .assistant, blocks: [toolCall(), .markdown("done")])
        #expect(ChatBlockSpacing.firstRenderedKind(callThenProse.blocks) == .toolCall)
        #expect(ChatBlockSpacing.lastRenderedKind(callThenProse.blocks) == .other)

        let empty = message(id: "c", role: .user, blocks: [])
        #expect(ChatBlockSpacing.firstRenderedKind(empty.blocks) == nil)
        #expect(ChatBlockSpacing.lastRenderedKind(empty.blocks) == nil)

        #expect(ChatBlockSpacing.lastRenderedKind([.markdown("go")], role: .user) == .userOrNotice(endsInRun: false))
        #expect(ChatBlockSpacing.lastRenderedKind(
            [.injected(.systemNote, text: "note")], role: .user
        ) == .userOrNotice(endsInRun: true))
        #expect(ChatBlockSpacing.lastRenderedKind([], role: .notice) == nil)
    }

    @Test func consecutiveToolCallsSitTighterThanAnythingElse() {
        #expect(ChatBlockSpacing.blockTopInset(
            previous: .toolCall,
            current: .toolCall,
            dimensions: dimensions
        ) == dimensions.toolCallSpacing)
        #expect(ChatBlockSpacing.rowTopInset(
            previous: .toolCall,
            current: .toolCall,
            dimensions: dimensions
        ) == dimensions.toolCallSpacing)
    }

    @Test func theAgentsTurnSpacesTheSameWithinAMessageAndAcrossMessages() {
        for (previous, current, expected) in [
            (ChatBlockSpacing.Kind.toolCall, ChatBlockSpacing.Kind.other, dimensions.toolSectionSpacing),
            (.turnGroup, .other, dimensions.toolSectionSpacing),
            (.other, .toolCall, dimensions.toolSectionSpacing),
            (.other, .turnGroup, dimensions.toolSectionSpacing),
            (.turnGroup, .toolCall, dimensions.toolCallSpacing),
            (.toolCall, .turnGroup, dimensions.toolCallSpacing),
            (.other, .other, dimensions.blockSpacing),
            (.other, .bubbleOrMove, dimensions.toolSectionSpacing),
            (.bubbleOrMove, .other, dimensions.toolSectionSpacing),
            (.toolCall, .bubbleOrMove, dimensions.toolSectionSpacing),
            (.bubbleOrMove, .toolCall, dimensions.toolSectionSpacing),
            (.bubbleOrMove, .bubbleOrMove, dimensions.blockSpacing)
        ] {
            #expect(ChatBlockSpacing.blockTopInset(
                previous: previous,
                current: current,
                dimensions: dimensions
            ) == expected)
            #expect(ChatBlockSpacing.rowTopInset(
                previous: previous,
                current: current,
                dimensions: dimensions
            ) == expected)
        }
    }

    @Test func aChangeOfSpeakerTakesTheMessageGap() {
        for current in [ChatBlockSpacing.Kind.toolCall, .other] {
            #expect(ChatBlockSpacing.rowTopInset(
                previous: .userOrNotice(endsInRun: false), current: current, dimensions: dimensions
            ) == dimensions.messageSpacing)
        }
        for previous in [ChatBlockSpacing.Kind.toolCall, .turnGroup, .other] {
            for role in [ChatMessage.Role.user, .notice] {
                #expect(ChatBlockSpacing.rowTopInset(
                    previous: previous, current: .other, role: role, dimensions: dimensions
                ) == dimensions.messageSpacing)
            }
        }
    }

    @Test func callAndProseAcrossTwoAssistantMessagesTakeTheSectionGap() {
        let callThenProse = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .assistant, blocks: [.markdown("Looking"), toolCall(id: "1")]),
                message(id: "b", role: .assistant, blocks: [.markdown("Found it")])
            ],
            dimensions: dimensions
        )
        #expect(callThenProse == [dimensions.verticalPadding, dimensions.toolSectionSpacing])
        let proseThenCall = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .assistant, blocks: [.markdown("Looking")]),
                message(id: "b", role: .assistant, blocks: [toolCall(id: "1")])
            ],
            dimensions: dimensions
        )
        #expect(proseThenCall == [dimensions.verticalPadding, dimensions.toolSectionSpacing])
    }

    @Test func userAndAssistantMessagesStayAMessageGapApart() {
        let insets = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .assistant, blocks: [.markdown("Done")]),
                message(id: "b", role: .user, blocks: [.markdown("Thanks")]),
                message(id: "c", role: .assistant, blocks: [toolCall(id: "1")]),
                message(id: "d", role: .user, blocks: [.markdown("Stop")])
            ],
            dimensions: dimensions
        )
        #expect(insets == [
            dimensions.verticalPadding,
            dimensions.messageSpacing,
            dimensions.messageSpacing,
            dimensions.messageSpacing
        ])
    }

    @Test func thinkingBetweenCallsKeepsTheRun() {
        let insets = ChatBlockSpacing.blockTopInsets(
            [toolCall(id: "1"), .thinking("hm"), toolCall(id: "2"), .markdown("done")],
            dimensions: dimensions
        )
        #expect(insets == [0, dimensions.toolCallSpacing, dimensions.toolCallSpacing, dimensions.toolSectionSpacing])
    }

    @Test func theGapsWidenFromTheRunToTheSectionToTheSpeaker() {
        for size: CGFloat in [11, 13, 16, 28] {
            let scale = Dimensions(bodySize: size)
            #expect(scale.toolCallSpacing < scale.blockSpacing)
            #expect(scale.blockSpacing < scale.toolSectionSpacing)
            #expect(scale.toolSectionSpacing < scale.messageSpacing)
            #expect(scale.toolSectionSpacing < scale.workingIndicatorSpacing)
        }
    }

    @Test func theFirstBlockOfAMessageTakesNoInset() {
        #expect(ChatBlockSpacing.blockTopInset(
            previous: nil,
            current: .other,
            dimensions: dimensions
        ) == 0)
    }

    @Test func theFirstRowTakesTheListsOwnInset() {
        #expect(ChatBlockSpacing.rowTopInset(
            previous: nil,
            current: .other,
            dimensions: dimensions
        ) == dimensions.verticalPadding)
    }

    @Test func aRunOfToolCallMessagesCollapsesWhileTheProseAroundItDoesNot() {
        let insets = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .user, blocks: [.markdown("go")]),
                message(id: "b", role: .assistant, blocks: [toolCall(id: "1")]),
                message(id: "c", role: .assistant, blocks: [toolCall(id: "2")]),
                message(id: "d", role: .assistant, blocks: [.markdown("done")])
            ],
            dimensions: dimensions
        )
        #expect(insets == [
            dimensions.verticalPadding,
            dimensions.messageSpacing,
            dimensions.toolCallSpacing,
            dimensions.toolSectionSpacing
        ])
    }

    @Test func aSkillOrSystemNoteBetweenCallsSitsTightInTheRun() {
        let insets = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .assistant, blocks: [toolCall(id: "1")]),
                message(id: "b", role: .user, blocks: [.injected(.skill(name: "debug"), text: "body")]),
                message(id: "c", role: .user, blocks: [.injected(.systemNote, text: "note")]),
                message(id: "d", role: .assistant, blocks: [toolCall(id: "2")]),
                message(id: "e", role: .user, blocks: [.injected(.interrupted, text: "[Request interrupted]")])
            ],
            dimensions: dimensions
        )
        #expect(insets == [
            dimensions.verticalPadding,
            dimensions.toolCallSpacing,
            dimensions.toolCallSpacing,
            dimensions.toolCallSpacing,
            dimensions.messageSpacing
        ])
    }

    /// A message ending in a call after prose is not "calls and nothing else",
    /// but the call opening the next message should still sit tight against
    /// it — the cliff PLUME-18 fixes.
    @Test func aCallAfterProseStillCollapsesWithACallInTheNextMessage() {
        let insets = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .assistant, blocks: [.markdown("Looking"), toolCall(id: "1")]),
                message(id: "b", role: .assistant, blocks: [toolCall(id: "2")])
            ],
            dimensions: dimensions
        )
        #expect(insets == [dimensions.verticalPadding, dimensions.toolCallSpacing])
    }

    /// A call the pending dock has taken over draws nothing, so a message
    /// whose only block is that call must not count as a tool-call row for
    /// whatever follows it.
    @Test func aMessageWhoseOnlyCallTheDockDrawsDoesNotCollapseWithWhatFollows() {
        let insets = ChatBlockSpacing.rowTopInsets(
            [
                message(id: "a", role: .assistant, blocks: [toolCall(id: "1")]),
                message(id: "b", role: .assistant, blocks: [.markdown("done")])
            ],
            hiddenToolUseIDs: ["1"],
            dimensions: dimensions
        )
        #expect(insets == [0, dimensions.verticalPadding])
    }

    /// The pending dock draws a stalled call instead of the row, so the block
    /// is not on screen to space anything against.
    @Test func aBlockTheDockDrawsIsSkipped() {
        let blocks: [ChatBlock] = [toolCall(id: "1"), toolCall(id: "2"), .markdown("done")]
        let insets = ChatBlockSpacing.blockTopInsets(
            blocks,
            hiddenToolUseIDs: ["2"],
            dimensions: dimensions
        )
        #expect(insets == [0, 0, dimensions.toolSectionSpacing])
        #expect(ChatBlockSpacing.lastRenderedKind(blocks, hiddenToolUseIDs: ["2"]) == .other)
        #expect(ChatBlockSpacing.lastRenderedKind(
            [toolCall(id: "1"), toolCall(id: "2")],
            hiddenToolUseIDs: ["2"]
        ) == .toolCall)
        #expect(ChatBlockSpacing.lastRenderedKind(
            [toolCall(id: "1")],
            hiddenToolUseIDs: ["1"]
        ) == nil)
    }

    @Test func theFirstRenderedBlockStillTakesNoInset() {
        let insets = ChatBlockSpacing.blockTopInsets(
            [toolCall(id: "1"), .markdown("done")],
            hiddenToolUseIDs: ["1"],
            dimensions: dimensions
        )
        #expect(insets == [0, 0])
    }
}
