import Foundation
import Testing
@testable import Plume

struct GitLabMentionSourceTests {
    private actor Server {
        var calls: [[String]] = []
        var authenticated = true

        func signOut() { authenticated = false }

        func run(_ arguments: [String], _: String) throws -> Data {
            calls.append(arguments)
            guard authenticated else { throw ForgeError(message: "Unauthorized") }
            return try GitLabMentionFixture.response(to: arguments)
        }
    }

    private func source(_ server: Server) -> GitLabMentionSource {
        GitLabMentionSource(run: { try await server.run($0, $1) }, resolve: { directory in
            (directory, RepositoryFacts(originURL: "git@\(directory.dropFirst()):group/sub/project.git", defaultBranch: "main"))
        }, override: { _ in nil })
    }

    @Test func relatedMergeRequestsUseAllThreeRolesAndReuseViewer() async throws {
        let server = Server()
        let source = source(server)
        let directory = "/gitlab.example.org"
        #expect(await source.isConfigured(in: directory))
        let query = MentionQuery(trigger: .bang, text: "", triggerLocation: 0, caretLocation: 1)
        let rows = await source.matches(for: query, in: directory)
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.candidate.source == .mergeRequests })
        let endpoints = await server.calls.compactMap(\.last)
        #expect(endpoints.filter { $0 == "user" }.count == 1)
        for role in ["author_id", "assignee_id", "reviewer_id"] {
            #expect(endpoints.contains { $0.contains("state=opened&\(role)=1") })
        }
        let entry = try #require(await source.mergeRequest(number: 17, in: directory))
        #expect(entry.url == "https://gitlab.example.org/group/sub/project/-/merge_requests/17")
        #expect(await server.calls.count == endpoints.count)
    }

    @Test func searchEscapesTextAndScopesExactLookupsToHostAndProject() async {
        let server = Server()
        let source = source(server)
        let query = MentionQuery(trigger: .bang, text: "CI & QA", triggerLocation: 0, caretLocation: 8)
        _ = await source.matches(for: query, in: "/gitlab.com")
        #expect(await server.calls.contains { $0.last?.contains("in=title&search=CI%20%26%20QA") == true })
        let entry = await source.mergeRequest(number: 23, in: "/gitlab.internal")
        #expect(entry?.url == "https://gitlab.internal/group/sub/project/-/merge_requests/23")
        #expect(await server.calls.contains { $0.contains("gitlab.internal") && $0.last?.contains("group%2Fsub%2Fproject/merge_requests") == true })
    }

    @Test func cancellingAColdSearchKeepsTheOpenListForTheNextSearch() async {
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        let server = Server()
        let source = GitLabMentionSource(run: { arguments, root in
            if arguments.last?.hasSuffix("&state=opened") == true {
                signalStart.yield(())
                for await _ in release { break }
            }
            return try await server.run(arguments, root)
        }, resolve: { directory in
            (directory, RepositoryFacts(originURL: "https://gitlab.com/group/app.git", defaultBranch: "main"))
        }, override: { _ in nil })
        let query = MentionQuery(trigger: .bang, text: "17", triggerLocation: 0, caretLocation: 3)
        let first = Task { await source.matches(for: query, in: "/repo", includingLookups: false) }
        for await _ in started { break }
        first.cancel()
        let second = Task { await source.matches(for: query, in: "/repo") }
        signalRelease.finish()
        #expect(await first.value.isEmpty)
        #expect(await second.value.count == 1)
        #expect(await server.calls.filter { $0.last?.hasSuffix("&state=opened") == true }.count == 1)
    }

    @Test func unsupportedOriginsAndMissingCredentialsAreIneligible() async {
        let server = Server()
        let source = source(server)
        #expect(await !source.isConfigured(in: "/github.com"))
        #expect(await server.calls.isEmpty)
        await server.signOut()
        #expect(await !source.isConfigured(in: "/gitlab.com"))
        #expect(await source.mergeRequest(number: 17, in: "/gitlab.com") == nil)
        #expect(await server.calls.count == 1)
    }
}
