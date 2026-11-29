import Foundation

/// The pull requests chat links name, looked up by repository and number
/// with one GraphQL call per repository through its forge CLI.
///
/// Answers are cached: an open pull request for `openLifetime`, a merged or
/// closed one for `settledLifetime`, and a definitive miss for
/// `missLifetime`. A failed call that names no missing pull request is
/// retried with backoff, then answers nothing and caches nothing.
actor PullRequestLinkSource {
    static let shared = PullRequestLinkSource()

    static let openLifetime: TimeInterval = 600
    static let settledLifetime: TimeInterval = 3600
    static let missLifetime: TimeInterval = 600
    static let retryDelays: [Duration] = [.milliseconds(500), .seconds(2)]
    static let batchLimit = 50

    typealias Key = PullRequestReference

    struct Entry: Equatable, Sendable {
        let number: Int
        let title: String
        let state: PullRequestState
        let isDraft: Bool
        /// The author's login.
        var author: String? = nil
        var reviewDecision: ReviewDecision = .none
    }

    enum Lookup: Equatable, Sendable {
        case found(Entry)
        /// The repository has no such pull request, or isn't visible.
        case missing
    }

    typealias Runner = @Sendable (_ arguments: [String]) async throws -> Data

    private struct Cached {
        let lookup: Lookup
        let at: Date
    }

    private var cache: [Key: Cached] = [:]
    private let allowsGitLabHost: @Sendable (String) async throws -> Bool
    private let runGitLab: Runner
    private let run: Runner
    private let sleep: @Sendable (Duration) async -> Void
    private let now: @Sendable () -> Date

    init(
        run: @escaping Runner = PullRequestLinkSource.runGH,
        runGitLab: @escaping Runner = GitLabLinkedRequests.run,
        allowsGitLabHost: @escaping @Sendable (String) async throws -> Bool = GitLabLinkedRequests.allowsHost,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.allowsGitLabHost = allowsGitLabHost
        self.runGitLab = runGitLab
        self.run = run
        self.sleep = sleep
        self.now = now
    }

    static let runGH: Runner = { arguments in
        try await GHCommand.run(arguments: arguments, in: NSHomeDirectory(), timeout: .seconds(15))
    }

    /// An answer for each key `gh` gave one for. A key left out had no
    /// answer, and is worth asking about again later.
    func lookUp(_ keys: Set<Key>) async -> [Key: Lookup] {
        var answers: [Key: Lookup] = [:]
        var wanted: [String: [Key]] = [:]
        for key in keys {
            if let cached = cache[key], now().timeIntervalSince(cached.at) < Self.lifetime(of: cached.lookup) {
                answers[key] = cached.lookup
            } else {
                wanted["\(key.host)/\(key.owner)/\(key.repo)", default: []].append(key)
            }
        }
        for repository in wanted.keys.sorted() {
            let keys = wanted[repository]!.sorted { $0.number < $1.number }
            for start in stride(from: 0, to: keys.count, by: Self.batchLimit) {
                let batch = Array(keys[start..<min(start + Self.batchLimit, keys.count)])
                for (key, lookup) in await fetch(batch) {
                    cache[key] = Cached(lookup: lookup, at: now())
                    answers[key] = lookup
                }
            }
        }
        return answers
    }

    private static func lifetime(of lookup: Lookup) -> TimeInterval {
        switch lookup {
        case .found(let entry): entry.state == .open ? openLifetime : settledLifetime
        case .missing: missLifetime
        }
    }

    /// `keys` all share one repository.
    private func fetch(_ keys: [Key]) async -> [Key: Lookup] {
        var answers: [Key: Lookup] = [:]
        var remaining = keys
        var retries = Self.retryDelays[...]
        while !remaining.isEmpty, !Task.isCancelled {
            do {
                if let first = remaining.first, first.forge == .gitlab {
                    let numbers = remaining.map(\.number)
                    let entries = try await GitLabLinkedRequests.fetch(
                        host: first.host, owner: first.owner, repo: first.repo, numbers: numbers,
                        run: runGitLab, allowsHost: allowsGitLabHost
                    )
                    for key in remaining {
                        answers[key] = entries[key.number].map {
                            .found(Entry(number: key.number, title: $0.mention.title, state: $0.mention.state,
                                         isDraft: $0.mention.isDraft, author: $0.author, reviewDecision: $0.mention.reviewDecision))
                        } ?? .missing
                    }
                    return answers
                }
                let data = try await run(Self.arguments(for: remaining))
                guard let decoded = Self.decode(data, numbers: remaining.map(\.number)) else { return answers }
                for key in remaining { answers[key] = decoded[key.number] ?? .missing }
                return answers
            } catch {
                let message = (error as? ForgeError)?.message ?? ""
                if Self.namesMissingRepository(message) {
                    for key in remaining { answers[key] = .missing }
                    return answers
                }
                let missing = Self.missingNumbers(in: message)
                if !missing.isEmpty {
                    for key in remaining where missing.contains(key.number) { answers[key] = .missing }
                    remaining.removeAll { missing.contains($0.number) }
                    continue
                }
                guard let delay = retries.popFirst() else { return answers }
                await sleep(delay)
            }
        }
        return answers
    }

    static func arguments(for keys: [Key]) -> [String] {
        let fields = keys.map { "p\($0.number): pullRequest(number: \($0.number)) { number title url state isDraft author { login } reviewDecision }" }
        let query = "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { \(fields.joined(separator: " ")) } }"
        // `-f`, not `-F`: `-F` would read a numeric repository name as a
        // number.
        return ["api", "graphql", "-f", "query=\(query)", "-f", "owner=\(keys[0].owner)", "-f", "name=\(keys[0].repo)"]
    }

    /// Nil for a body that isn't the shape asked for. A number absent from
    /// the result means GitHub answered null for it.
    static func decode(_ data: Data, numbers: [Int]) -> [Int: Lookup]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any]
        else { return nil }
        guard let repository = payload["repository"] as? [String: Any] else {
            return Dictionary(uniqueKeysWithValues: numbers.map { ($0, .missing) })
        }
        var lookups: [Int: Lookup] = [:]
        for number in numbers {
            guard let pull = repository["p\(number)"] as? [String: Any],
                  let title = pull["title"] as? String,
                  let state = (pull["state"] as? String).flatMap(PullRequestState.init(rawValue:))
            else {
                lookups[number] = .missing
                continue
            }
            lookups[number] = .found(Entry(
                number: number,
                title: title,
                state: state,
                isDraft: pull["isDraft"] as? Bool ?? false,
                author: (pull["author"] as? [String: Any])?["login"] as? String,
                reviewDecision: ReviewDecision(rawValue: pull["reviewDecision"] as? String)
            ))
        }
        return lookups
    }

    static func missingNumbers(in message: String) -> Set<Int> {
        let ns = message as NSString
        return Set(missingPullRequestPattern.matches(in: message, range: NSRange(location: 0, length: ns.length)).compactMap {
            Int(ns.substring(with: $0.range(at: 1)))
        })
    }

    static func namesMissingRepository(_ message: String) -> Bool {
        message.contains("Could not resolve to a Repository")
    }

    private static let missingPullRequestPattern = try! NSRegularExpression(
        pattern: #"Could not resolve to a PullRequest with the number of (\d+)"#
    )
}
