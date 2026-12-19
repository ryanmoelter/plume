import Foundation

/// The chat message ids of a child session's turn replies that reached its
/// parent, as stored in `TaskTab.repliesSentToParentRaw`: one id per line,
/// oldest first. Only the newest `limit` are kept.
nonisolated struct RepliesSentToParent: Equatable {
    static let limit = 200

    private(set) var ids: [String]

    init(raw: String) {
        ids = raw.split(separator: "\n").map(String.init)
    }

    var raw: String { ids.joined(separator: "\n") }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    mutating func insert(_ id: String) {
        guard !id.isEmpty, !id.contains("\n"), !ids.contains(id) else { return }
        ids.append(id)
        if ids.count > Self.limit { ids.removeFirst(ids.count - Self.limit) }
    }

    mutating func remove(_ id: String) {
        ids.removeAll { $0 == id }
    }

    /// The rendered message each stored id stands for. A reply is stored by
    /// the id its session reported, which is the rendered message's own id
    /// unless the transcript folded it into an earlier message.
    func messageIDs(aliases: [String: String]) -> Set<String> {
        Set(ids.map { aliases[$0] ?? $0 })
    }
}
