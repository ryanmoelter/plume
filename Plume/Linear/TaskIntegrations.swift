import Foundation

/// Per-tab integration state, stored as one JSON blob so a new integration
/// adds a field rather than a schema migration.
nonisolated struct TaskIntegrations: Codable, Equatable {
    var version = 1
    var linear: LinearTaskLinks?
    var pullRequests: PullRequestTaskLinks?

    init(version: Int = 1, linear: LinearTaskLinks? = nil, pullRequests: PullRequestTaskLinks? = nil) {
        self.version = version
        self.linear = linear
        self.pullRequests = pullRequests
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        linear = try? container.decodeIfPresent(LinearTaskLinks.self, forKey: .linear)
        pullRequests = try? container.decodeIfPresent(PullRequestTaskLinks.self, forKey: .pullRequests)
    }

    var isEmpty: Bool {
        (linear?.isEmpty ?? true) && (pullRequests?.isEmpty ?? true)
    }

    static func decode(_ data: Data?) -> TaskIntegrations {
        guard let data, let value = try? JSONDecoder().decode(TaskIntegrations.self, from: data) else {
            return TaskIntegrations()
        }
        return value
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }
}

nonisolated struct LinearTaskLinks: Codable, Equatable {
    var manual: [LinearIssueRef] = []
    var promoted: [LinearIssueRef] = []
    var agentStarted: [LinearIssueRef] = []
    /// Shown as mentioned whatever else links them, until linked again.
    var unlinked: [String] = []
    /// Never working here, and shown as mentioned only when another source
    /// on the tab names them, until linked again. A task-level unlink writes
    /// these on the tabs where the issue was not working.
    var suppressed: [String] = []

    init(
        manual: [LinearIssueRef] = [],
        promoted: [LinearIssueRef] = [],
        agentStarted: [LinearIssueRef] = [],
        unlinked: [String] = [],
        suppressed: [String] = []
    ) {
        self.manual = manual
        self.promoted = promoted
        self.agentStarted = agentStarted
        self.unlinked = unlinked
        self.suppressed = suppressed
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        manual = container.decodeLossyArray(LinearIssueRef.self, forKey: .manual)
        promoted = container.decodeLossyArray(LinearIssueRef.self, forKey: .promoted)
        agentStarted = container.decodeLossyArray(LinearIssueRef.self, forKey: .agentStarted)
        unlinked = container.decodeLossyArray(String.self, forKey: .unlinked)
        suppressed = container.decodeLossyArray(String.self, forKey: .suppressed)
        // Earlier builds hid an unlinked issue under `dismissed`.
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        for id in legacy.decodeLossyArray(String.self, forKey: .dismissed) where !unlinked.contains(id) {
            unlinked.append(id)
        }
    }

    var isEmpty: Bool {
        manual.isEmpty && promoted.isEmpty && agentStarted.isEmpty && unlinked.isEmpty && suppressed.isEmpty
    }

    mutating func link(_ ref: LinearIssueRef) {
        relink(ref.identifier)
        Self.add(ref, to: &manual)
    }

    mutating func promote(_ ref: LinearIssueRef) {
        relink(ref.identifier)
        Self.add(ref, to: &promoted)
    }

    /// Returns whether anything changed. An unlinked or suppressed issue
    /// stays that way.
    @discardableResult
    mutating func recordAgentStarted(_ ref: LinearIssueRef) -> Bool {
        guard !unlinked.contains(ref.identifier), !suppressed.contains(ref.identifier),
              !agentStarted.contains(where: { $0.identifier == ref.identifier })
        else { return false }
        agentStarted.append(ref)
        return true
    }

    /// Demotes the issue to mentioned, where it stays even with no agent
    /// evidence behind it.
    mutating func unlink(_ identifier: String) {
        let id = identifier.uppercased()
        removeLinks(id)
        suppressed.removeAll { $0 == id }
        if !unlinked.contains(id) { unlinked.append(id) }
    }

    mutating func suppress(_ identifier: String) {
        let id = identifier.uppercased()
        removeLinks(id)
        if !unlinked.contains(id), !suppressed.contains(id) { suppressed.append(id) }
    }

    private mutating func relink(_ identifier: String) {
        let id = identifier.uppercased()
        unlinked.removeAll { $0 == id }
        suppressed.removeAll { $0 == id }
    }

    private mutating func removeLinks(_ id: String) {
        manual.removeAll { $0.identifier == id }
        promoted.removeAll { $0.identifier == id }
        agentStarted.removeAll { $0.identifier == id }
    }

    private enum LegacyKeys: String, CodingKey {
        case dismissed
    }

    private static func add(_ ref: LinearIssueRef, to list: inout [LinearIssueRef]) {
        if !list.contains(where: { $0.identifier == ref.identifier }) { list.append(ref) }
    }
}

private nonisolated struct LossyElement<Element: Decodable>: Decodable {
    let value: Element?

    init(from decoder: any Decoder) throws {
        value = try? Element(from: decoder)
    }
}

nonisolated extension KeyedDecodingContainer {
    /// Skips a malformed element rather than dropping the whole list.
    func decodeLossyArray<Element: Decodable>(_ type: Element.Type, forKey key: Key) -> [Element] {
        let elements = try? decodeIfPresent([LossyElement<Element>].self, forKey: key)
        return (elements ?? []).compactMap(\.value)
    }
}
