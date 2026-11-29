import Foundation

/// A GitHub pull request or GitLab merge request linked in a conversation.
nonisolated struct PullRequestReference: Hashable, Sendable, Identifiable {
    let host: String
    let owner: String
    let repo: String
    let number: Int

    init(owner: String, repo: String, number: Int, host: String = "github.com") {
        self.host = host.lowercased()
        self.owner = owner.lowercased()
        self.repo = repo.lowercased()
        self.number = number
    }

    /// `owner/repo#123`, or a GitHub pull request URL.
    init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        let whole = NSRange(location: 0, length: ns.length)
        if let match = Self.shorthandPattern.firstMatch(in: trimmed, range: whole),
           let number = Int(ns.substring(with: match.range(at: 3))) {
            self.init(owner: ns.substring(with: match.range(at: 1)), repo: ns.substring(with: match.range(at: 2)), number: number)
        } else if let found = ConversationReferenceScanner.references(in: trimmed).pullRequests.first {
            self = found
        } else {
            return nil
        }
    }

    var forge: ForgeKind { host == "github.com" ? .github : .gitlab }
    var numberLabel: String { "\(forge == .gitlab ? "!" : "#")\(number)" }
    var url: String {
        let path = forge == .gitlab ? "-/merge_requests" : "pull"
        return "https://\(host)/\(owner)/\(repo)/\(path)/\(number)"
    }
    var id: String { url }

    /// `owner/repo#123`.
    var shorthand: String { "\(owner)/\(repo)#\(number)" }

    /// Whether `url` names this pull request, in any case and with any suffix.
    func matches(url: String?) -> Bool {
        guard let url, let found = ConversationReferenceScanner.references(in: url).pullRequests.first else { return false }
        return found == self
    }

    private static let shorthandPattern = try! NSRegularExpression(
        pattern: #"^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)#([0-9]+)$"#
    )
}
