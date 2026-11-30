import Foundation

/// The pull requests the user pinned to a task, stored in its
/// `TaskIntegrations`.
nonisolated struct PullRequestTaskLinks: Codable, Equatable {
    var pinned: [PullRequestReference] = []

    init(pinned: [PullRequestReference] = []) {
        self.pinned = pinned
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pinned = container.decodeLossyArray(PullRequestReference.self, forKey: .pinned)
    }

    var isEmpty: Bool { pinned.isEmpty }

    mutating func pin(_ reference: PullRequestReference) {
        if !pinned.contains(reference) { pinned.append(reference) }
    }

    mutating func unpin(_ reference: PullRequestReference) {
        pinned.removeAll { $0 == reference }
    }
}

nonisolated extension PullRequestReference: Codable {
    private enum CodingKeys: String, CodingKey {
        case owner, repo, number, host, scheme
    }

    nonisolated init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            owner: try container.decode(String.self, forKey: .owner),
            repo: try container.decode(String.self, forKey: .repo),
            number: try container.decode(Int.self, forKey: .number),
            host: try container.decodeIfPresent(String.self, forKey: .host) ?? "github.com",
            scheme: try container.decodeIfPresent(String.self, forKey: .scheme) ?? "https"
        )
    }

    nonisolated func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if scheme != "https" { try container.encode(scheme, forKey: .scheme) }
        if forge == .gitlab { try container.encode(host, forKey: .host) }
        try container.encode(owner, forKey: .owner)
        try container.encode(repo, forKey: .repo)
        try container.encode(number, forKey: .number)
    }

    nonisolated static func parse(_ text: String) -> PullRequestReference? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        let whole = NSRange(location: 0, length: ns.length)
        if let match = gitLabURLPattern.firstMatch(in: trimmed, range: whole),
           let number = Int(ns.substring(with: match.range(at: 4))), number > 0 {
            let authority = ns.substring(with: match.range(at: 1)).lowercased()
            let host = authority == "www.gitlab.com" ? "gitlab.com" : authority
            guard host != "github.com" else { return nil }
            return PullRequestReference(owner: ns.substring(with: match.range(at: 2)),
                                        repo: ns.substring(with: match.range(at: 3)), number: number, host: host,
                                        scheme: trimmed.lowercased().hasPrefix("http://") ? "http" : "https")
        }
        for (pattern, host) in [(urlPattern, "github.com"), (shorthandPattern, "github.com"),
                                (gitLabShorthandPattern, "gitlab.com")] {
            guard let match = pattern.firstMatch(in: trimmed, range: whole),
                  let number = Int(ns.substring(with: match.range(at: 3))), number > 0 else { continue }
            return PullRequestReference(owner: ns.substring(with: match.range(at: 1)),
                                        repo: ns.substring(with: match.range(at: 2)), number: number, host: host)
        }
        return nil
    }

    static let gitLabAuthorityPattern = #"(?:[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?|\[[A-Fa-f0-9:]+\])(?::[0-9]{1,5})?"#

    private nonisolated static let gitLabURLPattern = try! NSRegularExpression(
        pattern: #"^(?:https?://)?(\#(gitLabAuthorityPattern))/([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)/([A-Za-z0-9_.-]+)/-/merge_requests/([0-9]{1,9})(?:[/?#]\S*)?$"#,
        options: .caseInsensitive
    )

    private nonisolated static let gitLabShorthandPattern = try! NSRegularExpression(
        pattern: #"^([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*)/([A-Za-z0-9_.-]+)!([0-9]{1,9})$"#
    )

    private nonisolated static let urlPattern = try! NSRegularExpression(
        pattern: #"^(?:https?://)?(?:www\.)?github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9_.-]+)/pull/([0-9]{1,9})(?:[/?#]\S*)?$"#,
        options: .caseInsensitive
    )

    private nonisolated static let shorthandPattern = try! NSRegularExpression(
        pattern: #"^([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)/([A-Za-z0-9._-]+)#([0-9]{1,9})$"#
    )
}

nonisolated enum LinkedPullRequestRole: Equatable, Sendable {
    case pinned
    /// Named in the conversation but not pinned.
    case mentioned
}

nonisolated struct LinkedPullRequest: Equatable, Sendable, Identifiable {
    let reference: PullRequestReference
    let role: LinkedPullRequestRole

    var id: String { reference.id }

    /// Pinned first, each in its own order. A pinned pull request the
    /// conversation also names shows once, as pinned.
    static func merge(pinned: [PullRequestReference], mentioned: [PullRequestReference]) -> [LinkedPullRequest] {
        var seen: Set<PullRequestReference> = []
        var result: [LinkedPullRequest] = []
        for reference in pinned where seen.insert(reference).inserted {
            result.append(LinkedPullRequest(reference: reference, role: .pinned))
        }
        for reference in mentioned where seen.insert(reference).inserted {
            result.append(LinkedPullRequest(reference: reference, role: .mentioned))
        }
        return result
    }
}
