import Foundation

/// Finds a tab's unanswered messages in a replayed conversation.
///
/// The rule: an unanswered message counts as still in the chat only when the
/// replay holds exactly what was sent, with every image the tab still has the
/// data of, after everything answered before it.
/// Any doubt returns it to the composer, where nothing sends by itself.
///
/// A replay runs messages with no reply between them into one, so a replayed
/// message may be several of the tab's, whole and in order. Of messages that
/// read the same, only the newest counts: the user sent it again.
nonisolated struct AntigravityReplayMatch {
    typealias Entry = AntigravityItemStore.Entry

    /// By the replayed entry's ID.
    private(set) var found: [String: AntigravityItemStore.Unanswered] = [:]
    private(set) var missing: [[UserContentBlock]] = []

    init(current: [Entry], replayed: [Entry]) {
        guard current.contains(where: { $0.unanswered != nil }) else { return }
        let tab = current.compactMap(Line.init)
        let replay = replayed.compactMap(Line.init)
        var written: [Int: [String]] = [:]
        for (index, line) in tab.enumerated() {
            guard let blocks = line.entry.unansweredBlocks, blocks.hasContent,
                  !tab[(index + 1)...].contains(where: { $0.isUser && $0.shown == line.shown && $0.images == line.images })
            else { continue }
            let answered = tab.indices.prefix(index).filter { tab[$0].entry.unanswered == nil }
            let start = Self.lastShared(of: answered, in: tab, with: replay)
            let candidates = tab[start.tab...].filter(\.isUser)
            let images = Set(blocks.images.map(\.base64))
            let match = replay.indices[start.replay...].first { position in
                let line = replay[position]
                guard line.isUser, images.isSubset(of: line.images) else { return false }
                let sent = tab[index].sent
                return sent.isEmpty || Self.messages(in: line.sent, from: candidates).contains(sent)
            }
            if let match {
                written[match, default: []].append(blocks.plainText)
            } else {
                missing.append(blocks)
            }
        }
        for (position, texts) in written {
            let line = replay[position]
            let isAllShown = texts.count == 1 && Line.compact(texts[0]) == line.shown
            found[line.entry.id] = .init(text: isAllShown ? nil : texts.filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
    }

    /// Where the tab and the replay go on after the newest of the `answered`
    /// lines they share. Where the replay holds that line more than once, the
    /// one with the most of the same lines before it is meant, then the last.
    private static func lastShared(
        of answered: [Int], in tab: [Line], with replay: [Line]
    ) -> (tab: Int, replay: Int) {
        for (offset, index) in answered.enumerated().reversed() where !tab[index].sent.isEmpty {
            func sharedBefore(_ position: Int) -> Int {
                zip(answered[...offset].reversed(), replay[...position].reversed()).prefix { tab[$0].reads(as: $1) }.count
            }
            let positions = replay.indices.filter { replay[$0].reads(as: tab[index]) }
            if let position = positions.max(by: { (sharedBefore($0), $0) < (sharedBefore($1), $1) }) {
                return (index + 1, position + 1)
            }
        }
        return (0, 0)
    }

    /// The candidates that make up `text`: one that reads just the same, or
    /// several in order. Empty when it holds anything else.
    private static func messages(in text: String, from candidates: [Line]) -> [String] {
        if candidates.contains(where: { $0.sent == text }) { return [text] }
        var deadEnds: Set<[Int]> = []
        func split(_ rest: Substring, from start: Int) -> [String]? {
            if rest.isEmpty { return [] }
            guard deadEnds.insert([rest.count, start]).inserted else { return nil }
            for index in candidates.indices[start...].reversed() {
                let sent = candidates[index].sent
                guard !sent.isEmpty, rest.hasPrefix(sent) else { continue }
                if let others = split(rest.dropFirst(sent.count), from: index + 1) { return [sent] + others }
            }
            return nil
        }
        return split(text[...], from: 0) ?? []
    }

    /// A message or a reply. Antigravity keeps its own spacing, so text
    /// compares without any.
    private struct Line {
        let entry: Entry
        let isUser: Bool
        let shown: String
        let sent: String
        var images: Set<String> = []

        init?(_ entry: Entry) {
            self.entry = entry
            switch entry.kind {
            case .user(let blocks):
                isUser = true
                shown = Self.compact(blocks.compactMap { if case .markdown(let text) = $0 { text } else { nil } }.joined())
                sent = entry.sentText.map(Self.compact) ?? shown
                images = Set(blocks.compactMap { if case .image(let image) = $0 { image.base64 } else { nil } })
            case .assistantText(let text, _):
                isUser = false
                shown = Self.compact(text)
                sent = shown
                if shown.isEmpty { return nil }
            case .thought, .toolCall, .plan:
                return nil
            }
        }

        func reads(as other: Line) -> Bool { isUser == other.isUser && sent == other.sent }

        static func compact(_ text: String) -> String { text.filter { !$0.isWhitespace } }
    }
}
