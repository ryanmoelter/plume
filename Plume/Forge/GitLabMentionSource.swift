import Foundation

actor GitLabMentionSource {
    static let shared = GitLabMentionSource()

    typealias Entry = MentionCandidate.PullRequestEntry
    typealias Runner = PullRequestMentionSource.Runner

    private struct Project: Hashable {
        let root: String
        let host: String
        let path: String
    }

    private struct Cached<Value> {
        let value: Value
        let expires: Date
    }

    private let run: Runner
    private let resolve: PullRequestMentionSource.Resolver
    private let override: @Sendable (String) async -> ForgeKind?
    private let now: @Sendable () -> Date
    private var projects: [String: Cached<Project?>] = [:]
    private var viewers: [String: Cached<Int?>] = [:]
    private var viewerLoads: [String: Task<Int?, Never>] = [:]
    private var openListLoads: [Project: Task<[Entry], Never>] = [:]
    private var lists: [Project: [String: Cached<[Entry]>]] = [:]
    private var retryAfter: [Project: Date] = [:]

    init(
        run: @escaping Runner = GitLabMentionSource.runGLab,
        resolve: @escaping PullRequestMentionSource.Resolver = PullRequestStore.resolveWithGit,
        override: @escaping @Sendable (String) async -> ForgeKind? = { root in
            await MainActor.run { PullRequestStore.shared.forgeOverride(root) }
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.run = run
        self.resolve = resolve
        self.override = override
        self.now = now
    }

    nonisolated static let runGLab: Runner = { arguments, root in
#if DEBUG
        if ProcessInfo.processInfo.environment["PLUME_GITLAB_MENTION_FIXTURE"] == "1" {
            return try GitLabMentionFixture.response(to: arguments)
        }
#endif
        return try await GHCommand.run(command: ["glab"] + arguments, in: root, timeout: .seconds(10))
    }

    private func project(in directory: String?) async -> Project? {
        guard let directory else { return nil }
        if let cached = projects[directory], cached.expires > now() { return cached.value }
        var project: Project?
        if let resolved = await resolve(directory) {
            let origin = resolved.facts.originURL
            if ForgeKind.resolving(originURL: origin, override: await override(resolved.repository)) == .gitlab,
               let host = GitLabQuery.hostname(originURL: origin), let path = GitLabQuery.fullPath(originURL: origin) {
                project = Project(root: resolved.repository, host: host, path: path)
            }
        }
        projects[directory] = Cached(value: project, expires: now().addingTimeInterval(PullRequestMentionSource.cacheLifetime))
        return project
    }

    private func viewer(for project: Project) async -> Int? {
        if let cached = viewers[project.host], cached.expires > now() { return cached.value }
        if let load = viewerLoads[project.host] { return await load.value }
        let load = Task { [run] () -> Int? in
            struct User: Decodable { let id: Int }
            guard let data = try? await run(["api", "--hostname", project.host, "user"], project.root) else { return nil }
            return try? JSONDecoder().decode(User.self, from: data).id
        }
        viewerLoads[project.host] = load
        let id = await load.value
        viewerLoads[project.host] = nil
        let ttl = id == nil ? PullRequestMentionSource.failureBackoff : PullRequestMentionSource.cacheLifetime
        viewers[project.host] = Cached(value: id, expires: now().addingTimeInterval(ttl))
        return id
    }

    struct Eligibility: Sendable {
        let configured: Bool
        let expires: Date
    }

    func eligibility(in directory: String) async -> Eligibility {
        guard let project = await project(in: directory) else {
            return Eligibility(configured: false, expires: projects[directory]?.expires ?? now())
        }
        let configured = await viewer(for: project) != nil
        let expires = min(projects[directory]?.expires ?? now(), viewers[project.host]?.expires ?? now())
        return Eligibility(configured: configured, expires: expires)
    }

    func isConfigured(in directory: String?) async -> Bool {
        guard let directory else { return false }
        return await eligibility(in: directory).configured
    }

    func matches(
        for query: MentionQuery, in directory: String?, includingLookups: Bool = true,
        limit: Int = PullRequestMentionMatcher.defaultLimit
    ) async -> [RankedMention] {
        guard query.sources.contains(.mergeRequests), let project = await project(in: directory),
              let viewer = await viewer(for: project) else { return [] }
        var term = query.text.trimmingCharacters(in: .whitespaces)
        if term.hasPrefix("!") { term.removeFirst() }
        var entries: [Entry] = []
        if term.isEmpty {
            for role in ["author_id", "assignee_id", "reviewer_id"] {
                entries += await list("state=opened&\(role)=\(viewer)", in: project, fetch: includingLookups)
            }
        } else {
            entries = await openList(in: project)
            guard !Task.isCancelled else { return [] }
            if let number = PullRequestMentionSource.number(in: term) {
                if !entries.contains(where: { $0.number == number }) {
                    entries += await list("iids%5B%5D=\(number)", in: project, fetch: includingLookups)
                }
            } else if term.count >= PullRequestMentionSource.minimumSearchLength {
                entries += await list("in=title&search=" + Self.encode(term), in: project, fetch: includingLookups)
            }
        }
        guard !Task.isCancelled else { return [] }
        var seen = Set<Int>()
        return PullRequestMentionMatcher.matches(term, in: entries.filter { seen.insert($0.number).inserted }, limit: limit, mergeRequests: true)
    }

    func mergeRequest(number: Int, in directory: String) async -> Entry? {
        guard let project = await project(in: directory), await viewer(for: project) != nil else { return nil }
        for cached in lists[project, default: [:]].values where cached.expires > now() {
            if let entry = cached.value.first(where: { $0.number == number }) { return entry }
        }
        return await list("iids%5B%5D=\(number)", in: project, fetch: true).first
    }

    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    private func openList(in project: Project) async -> [Entry] {
        if let cached = lists[project]?["state=opened"], cached.expires > now() { return cached.value }
        if let load = openListLoads[project] { return await load.value }
        guard !Task.isCancelled else { return [] }
        let load = Task { await list("state=opened", in: project, fetch: true) }
        openListLoads[project] = load
        let entries = await load.value
        openListLoads[project] = nil
        return entries
    }

    private func list(_ filter: String, in project: Project, fetch: Bool) async -> [Entry] {
        let cached = lists[project]?[filter]
        if let cached, cached.expires > now() { return cached.value }
        guard fetch, !Task.isCancelled, retryAfter[project] ?? .distantPast <= now() else { return cached?.value ?? [] }
        let endpoint = "projects/\(Self.encode(project.path))/merge_requests?scope=all&order_by=updated_at&sort=desc&per_page=50&\(filter)"
        do {
            let data = try await run(["api", "--hostname", project.host, endpoint], project.root)
            let entries = try JSONDecoder().decode([MergeRequest].self, from: data).map(\.entry)
            try Task.checkCancellation()
            lists[project, default: [:]] = lists[project, default: [:]].filter { $0.value.expires > now() }
            lists[project, default: [:]][filter] = Cached(value: entries, expires: now().addingTimeInterval(PullRequestMentionSource.cacheLifetime))
            return entries
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                retryAfter[project] = now().addingTimeInterval(PullRequestMentionSource.failureBackoff)
            }
            return cached?.value ?? []
        }
    }

    nonisolated private struct MergeRequest: Decodable {
        let iid: Int
        let title: String
        let web_url: String
        let state: String
        let draft: Bool?
        let updated_at: String?

        var entry: Entry {
            Entry(number: iid, title: title, url: web_url, state: state == "merged" ? .merged : state == "closed" ? .closed : .open,
                  isDraft: draft ?? false, updatedAt: updated_at.flatMap { try? Date.ISO8601FormatStyle().parse($0) })
        }
    }
}

#if DEBUG
nonisolated enum GitLabMentionFixture {
    static func response(to arguments: [String]) throws -> Data {
        guard let endpoint = arguments.last else { throw GitLabQuery.MalformedResponse() }
        if endpoint == "user" { return Data(#"{"id":1}"#.utf8) }
        guard let components = URLComponents(string: endpoint),
              let host = arguments.dropFirst(2).first else { throw GitLabQuery.MalformedResponse() }
        let path = components.path.split(separator: "/").dropFirst().dropLast().joined(separator: "/")
        guard !path.isEmpty else { throw GitLabQuery.MalformedResponse() }
        let query = components.queryItems ?? []
        let records = [(17, "Fix composer selection"), (23, "Improve release notes")]
        let rows: [[String: Any]] = records.compactMap { number, title in
            if let iid = query.first(where: { $0.name == "iids[]" })?.value, iid != String(number) { return nil }
            if let term = query.first(where: { $0.name == "search" })?.value, !title.localizedCaseInsensitiveContains(term) { return nil }
            return ["iid": number, "title": title, "web_url": "https://\(host)/\(path)/-/merge_requests/\(number)", "state": "opened"]
        }
        return try JSONSerialization.data(withJSONObject: rows)
    }
}

#endif
