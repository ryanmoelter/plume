import Foundation

/// A message a session has written to its CLI that the transcript does not
/// carry yet, drawn where it was sent until it does.
///
/// The row sits after the last transcript row that existed when it was
/// sent, or that is the copy of a message sent before it, so rows written
/// later land below it. A reply still streaming at send time sits above it.
///
/// The session records one at the moment the line leaves for the CLI, never
/// while it waits in Plume's queue, where it shows as a chip instead. A
/// Claude Code message sent into a running turn keeps its delivering chip
/// until the CLI takes it in, because until then it can still be withdrawn.
nonisolated struct OptimisticSentMessage: Identifiable, Equatable {
    /// The row's list identity, stable from send until the transcript's copy
    /// replaces it.
    let id: String
    let text: String
    let images: [ChatImage]
    let sentAt: Date
    /// The uuid the CLI writes the line under, when the transport names one
    /// up front. A slash command may write no row under it.
    var transcriptID: String?
    /// The Codex turn the message started or steered, once known. Its rows'
    /// ids carry it.
    var turnID: String?
    /// Sent into a running turn as a steer, so the turn's first user row is
    /// the prompt that started it, never this message's copy.
    var steersTurn: Bool
    /// User rows the transcript already held when the message was sent, which
    /// can never be its copy. A text match alone would let an earlier "yes"
    /// settle a second one.
    var earlierRowIDs: Set<String>
    /// The transcript row the message was sent after. Nil for a transcript
    /// that was empty, which leaves the row at the end.
    var anchorID: String?
    /// The reply streaming when the message was sent, which the transcript
    /// did not hold yet. Kept once a copy moves `anchorID`, since the reply
    /// can still land below that copy.
    var liveAnchorID: String?

    init(
        blocks: [UserContentBlock],
        transcriptID: String? = nil,
        turnID: String? = nil,
        steersTurn: Bool = false,
        earlierRowIDs: Set<String> = [],
        anchorID: String? = nil,
        liveAnchorID: String? = nil,
        sentAt: Date = Date(),
        id: String = OptimisticRow.idPrefix + "sent." + UUID().uuidString
    ) {
        self.id = id
        self.text = blocks.plainText
        self.images = blocks.compactMap { if case .image(let image) = $0 { image } else { nil } }
        self.sentAt = sentAt
        self.transcriptID = transcriptID
        self.turnID = turnID
        self.steersTurn = steersTurn
        self.earlierRowIDs = earlierRowIDs
        self.anchorID = anchorID
        self.liveAnchorID = liveAnchorID
    }

    var message: ChatMessage {
        ChatMessage(
            id: id,
            role: .user,
            blocks: OptimisticRow.blocks(text: text, images: images),
            timestamp: sentAt,
            sentID: transcriptID,
            followsMessageID: liveAnchorID ?? anchorID
        )
    }

    /// Where the row goes in a transcript whose ids map to these positions:
    /// after the later of its anchors the transcript holds. Nil appends it
    /// at the end: the transcript was empty, or holds neither anchor.
    func anchorPosition(in positions: [String: Int]) -> Int? {
        [liveAnchorID, anchorID].compactMap { $0.flatMap { positions[$0] } }.max()
    }

    /// Whether the transport named `row` as this message's copy.
    /// A uuid match ignores `earlierRowIDs`: a message sent into a running
    /// turn is recorded only once the CLI takes it in, by which time its row
    /// may already have been read.
    func isNamed(by row: ChatMessage) -> Bool {
        guard row.role == .user else { return false }
        if let transcriptID, row.id == transcriptID || row.sentID == transcriptID { return true }
        guard let turnID, !earlierRowIDs.contains(row.id) else { return false }
        return row.id.hasPrefix(Self.rowIDPrefix(turnID: turnID))
    }

    private static func rowIDPrefix(turnID: String) -> String {
        CodexItemStore.messageID(itemID: "", turnID: turnID)
    }

    /// A steer recorded before its turn's prompt row was read would
    /// otherwise take that row by its turn id, since nothing else may
    /// claim it: a first message has no sent message of its own.
    private func excludingTurnOpener(in userRows: [ChatMessage]) -> Self {
        guard steersTurn, let turnID,
              let opener = userRows.first(where: { $0.id.hasPrefix(Self.rowIDPrefix(turnID: turnID)) })
        else { return self }
        var message = self
        message.earlierRowIDs.insert(opener.id)
        return message
    }

    /// Whether `row` reads as this message, for a line the transport did not
    /// name.
    func isCarried(by row: ChatMessage) -> Bool {
        !earlierRowIDs.contains(row.id) && OptimisticRow.carries(row, text: text)
    }

    /// The messages `transcript` does not carry yet, in the order they were
    /// sent. Each transcript row settles at most one message. Rows the
    /// transport named go to their messages first, so a text match never
    /// takes a row another message was sent under; the rest go by text to
    /// the earliest message they fit, so a repeated message waits for its
    /// own row. The rows this settled join every remaining message's
    /// `earlierRowIDs`, so they stay spoken for once their messages are gone,
    /// and a remaining message anchors on the latest of them sent before it.
    static func unsettled(_ sent: [Self], in transcript: [ChatMessage]) -> [Self] {
        guard !sent.isEmpty else { return [] }
        let userRows = transcript.filter { $0.role == .user }
        let sent = sent.map { $0.excludingTurnOpener(in: userRows) }
        var claimed: Set<String> = []
        var settledBy: [String: String] = [:]
        for match in [isNamed, isCarried] as [(Self) -> (ChatMessage) -> Bool] {
            for message in sent where settledBy[message.id] == nil {
                guard let row = userRows.first(where: { !claimed.contains($0.id) && match(message)($0) }) else { continue }
                claimed.insert(row.id)
                settledBy[message.id] = row.id
            }
        }
        guard !settledBy.isEmpty else { return sent }
        let positions = transcriptPositions(transcript)
        var latestCopy: (position: Int, id: String)?
        return sent.compactMap { message in
            if let rowID = settledBy[message.id] {
                if let position = positions[rowID], position > latestCopy?.position ?? -1 {
                    latestCopy = (position, rowID)
                }
                return nil
            }
            var message = message
            message.earlierRowIDs.formUnion(claimed)
            let position = message.anchorPosition(in: positions)
            // An anchor the transcript no longer holds already appends.
            if let latestCopy, position.map({ $0 < latestCopy.position }) ?? (message.anchorID == nil) {
                message.anchorID = latestCopy.id
            }
            return message
        }
    }

    /// Each message's position by id. A repeated id takes its last.
    static func transcriptPositions(_ transcript: [ChatMessage]) -> [String: Int] {
        Dictionary(transcript.enumerated().map { ($1.id, $0) }) { _, last in last }
    }
}

@MainActor
extension OptimisticSentMessage {
    /// The record of `blocks` leaving for the CLI, or nil when there is
    /// nothing to draw or the tab's first message already stands in for it.
    static func recording(
        _ blocks: [UserContentBlock],
        tabID: UUID,
        transcript: [ChatMessage],
        transcriptID: String? = nil,
        turnID: String? = nil,
        steersTurn: Bool = false,
        liveMessageID: String? = nil,
        firstMessages: PendingFirstMessageStore = .shared
    ) -> Self? {
        guard blocks.hasContent else { return nil }
        if let first = firstMessages.message(forTab: tabID),
           first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            == blocks.plainText.trimmingCharacters(in: .whitespacesAndNewlines) {
            return nil
        }
        return OptimisticSentMessage(
            blocks: blocks,
            transcriptID: transcriptID,
            turnID: turnID,
            steersTurn: steersTurn,
            earlierRowIDs: Set(transcript.lazy.filter { $0.role == .user }.map(\.id)),
            anchorID: transcript.last?.id,
            liveAnchorID: liveMessageID.flatMap { id in transcript.contains { $0.id == id } ? nil : id }
        )
    }
}
