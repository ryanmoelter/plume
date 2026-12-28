import Foundation
import Testing

@testable import Plume

@MainActor
struct AntigravityResumableSessionsTests {
    // MARK: - ACPRPC session/list codecs & capabilities

    @Test func parsesSessionListCapabilitiesInCamelAndSnakeCase() {
        let camelObject = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["list": .object([:])])
            ])
        ]))
        #expect(camelObject.supportsList)

        let snakeObject = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "session_capabilities": .object(["list": .object([:]), "resume": .object([:])])
            ])
        ]))
        #expect(snakeObject.supportsList)
        #expect(snakeObject.supportsResume)

        let boolTrue = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["list": .bool(true)])
            ])
        ]))
        #expect(boolTrue.supportsList)

        let boolFalse = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["list": .bool(false)])
            ])
        ]))
        #expect(!boolFalse.supportsList)

        let omitted = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "loadSession": .bool(true)
            ])
        ]))
        #expect(!omitted.supportsList)
    }

    @Test func encodesSessionListParamsAndDecodesResponseWithStandardAndFractionalISO8601() throws {
        #expect(ACPRPC.sessionListParams(cwd: "/repo/a") == .object([
            "cwd": .string("/repo/a")
        ]))
        #expect(ACPRPC.sessionListParams(cwd: "/repo/a", cursor: "tok_2") == .object([
            "cwd": .string("/repo/a"),
            "cursor": .string("tok_2")
        ]))
        #expect(ACPRPC.sessionListParams(cwd: nil, cursor: nil) == .object([:]))
        #expect(ACPRPC.sessionListParams(cwd: "", cursor: "") == .object([:]))

        let payload: JSONValue = .object([
            "sessions": .array([
                .object([
                    "sessionId": .string("2122a79c-3186-470e-8b69-8ed5348f8237"),
                    "cwd": .string("/Users/me/repo"),
                    "title": .string("Antigravity Integration Plan Mode Setting"),
                    "updatedAt": .string("2026-12-26T07:04:07Z")
                ]),
                .object([
                    "session_id": .string("sess-fractional"),
                    "cwd": .string("/Users/me/repo"),
                    "title": .string("  Trimmed Title  "),
                    "updated_at": .string("2026-12-26T07:05:08.250Z")
                ]),
                .object([
                    "sessionId": .string("sess-minimal"),
                    "title": .string("   ")
                ]),
                .object([
                    "sessionId": .string(""),
                    "cwd": .string("/Users/me/repo")
                ])
            ]),
            "nextCursor": .string("page-2")
        ])

        let response = ACPRPC.SessionListResponse(json: payload)
        #expect(response.nextCursor == "page-2")
        #expect(response.sessions.count == 3)

        let first = response.sessions[0]
        #expect(first.sessionID == "2122a79c-3186-470e-8b69-8ed5348f8237")
        #expect(first.cwd == "/Users/me/repo")
        #expect(first.title == "Antigravity Integration Plan Mode Setting")
        let firstDate = try #require(first.updatedAt)

        let second = response.sessions[1]
        #expect(second.sessionID == "sess-fractional")
        #expect(second.title == "Trimmed Title")
        let secondDate = try #require(second.updatedAt)
        #expect(secondDate > firstDate)
        #expect(abs(secondDate.timeIntervalSince(firstDate) - 61.25) < 0.001)

        let minimal = response.sessions[2]
        #expect(minimal.sessionID == "sess-minimal")
        #expect(minimal.cwd.isEmpty)
        #expect(minimal.title == nil)
        #expect(minimal.updatedAt == nil)

        // Snake-case next_cursor fallback and empty cursor normalization.
        let snakeCursor = ACPRPC.SessionListResponse(json: .object([
            "sessions": .array([]),
            "next_cursor": .string("snake-2")
        ]))
        #expect(snakeCursor.nextCursor == "snake-2")

        let blankCursor = ACPRPC.SessionListResponse(json: .object([
            "sessions": .array([]),
            "nextCursor": .string("   ")
        ]))
        #expect(blankCursor.nextCursor == nil)
    }

    // MARK: - Pagination, deduplication, and caps

    @Test func aggregatesAcrossDirectoriesPaginatesDeduplicatesKeepingNewestAndSorts() async throws {
        var calls: [JSONValue] = []
        let sessions = try await AntigravityResumableSessions.loadPages(
            directories: ["/repo", "/repo/.wt/feature"]
        ) { params in
            calls.append(params)
            let cwd = params["cwd"]?.stringValue
            let cursor = params["cursor"]?.stringValue
            switch (cwd, cursor) {
            case ("/repo", nil):
                return .object([
                    "sessions": .array([
                        .object([
                            "sessionId": .string("s-shared"),
                            "cwd": .string("/repo"),
                            "title": .string("Stale copy"),
                            "updatedAt": .string("2026-12-26T05:00:00Z")
                        ]),
                        .object([
                            "sessionId": .string("s-no-date"),
                            "cwd": .string("")
                        ])
                    ]),
                    "nextCursor": .string("p2")
                ])
            case ("/repo", "p2"):
                return .object([
                    "sessions": .array([
                        .object([
                            "sessionId": .string("s-middle"),
                            "cwd": .string("/repo"),
                            "title": .string("Middle session"),
                            "updatedAt": .string("2026-12-26T06:00:00Z")
                        ])
                    ])
                ])
            case ("/repo/.wt/feature", nil):
                return .object([
                    "sessions": .array([
                        .object([
                            "sessionId": .string("s-shared"),
                            "cwd": .string("/repo/.wt/feature"),
                            "title": .string("Newer worktree copy"),
                            "updatedAt": .string("2026-12-26T07:00:00Z")
                        ])
                    ])
                ])
            default:
                return .object(["sessions": .array([])])
            }
        }

        #expect(calls == [
            .object(["cwd": .string("/repo")]),
            .object(["cwd": .string("/repo"), "cursor": .string("p2")]),
            .object(["cwd": .string("/repo/.wt/feature")])
        ])
        #expect(sessions.map(\.sessionID) == ["s-shared", "s-middle", "s-no-date"])
        #expect(sessions[0].title == "Newer worktree copy")
        #expect(sessions[0].workingDirectory == "/repo/.wt/feature")
        #expect(sessions[2].workingDirectory == "/repo")
        #expect(sessions[2].lastModified == .distantPast)
        #expect(sessions.allSatisfy { $0.transcriptPath.isEmpty && $0.firstUserMessage == nil })
    }

    @Test func throwsOnRepeatedCursorAndRespectsPageCap() async throws {
        await #expect(throws: AntigravityResumableSessions.DiscoveryError.repeatedCursor) {
            _ = try await AntigravityResumableSessions.loadPages(directories: ["/repo"]) { _ in
                .object([
                    "sessions": .array([]),
                    "nextCursor": .string("loop")
                ])
            }
        }

        var page = 0
        let capped = try await AntigravityResumableSessions.loadPages(
            directories: ["/repo"],
            maxPagesPerDirectory: 3
        ) { _ in
            page += 1
            return .object([
                "sessions": .array([
                    .object([
                        "sessionId": .string("s-\(page)"),
                        "cwd": .string("/repo"),
                        "updatedAt": .string("2026-12-26T0\(page):00:00Z")
                    ])
                ]),
                "nextCursor": .string("cursor-\(page)")
            ])
        }
        #expect(page == 3)
        #expect(capped.map(\.sessionID) == ["s-3", "s-2", "s-1"])
    }

    // MARK: - End-to-end client flows

    @Test func returnsEmptyCleanlyWhenServerDoesNotAdvertiseSessionListCapability() async throws {
        var sentMethods: [String] = []
        var createdClient: ACPClient?

        let loader = AntigravityResumableSessions(
            clientFactory: {
                var clientRef: ACPClient?
                let client = ACPClient { line in
                    guard case .serverRequest(let id, let method, _)? = ACPRPC.decode(line: line) else {
                        return false
                    }
                    sentMethods.append(method)
                    Task { @MainActor in
                        guard let clientRef else { return }
                        if method == "initialize" {
                            let response = ACPRPC.encodeResponse(
                                id: id,
                                result: .object([
                                    "protocolVersion": .number(1),
                                    "agentCapabilities": .object([
                                        "loadSession": .bool(true),
                                        "sessionCapabilities": .object(["resume": .object([:])])
                                    ])
                                ])
                            )!
                            clientRef.receive(line: response)
                        }
                    }
                    return true
                }
                clientRef = client
                createdClient = client
                return client
            },
            worktreesProvider: { _ in [] }
        )

        let result = try await loader.load(workingDirectory: "/repo", repoPath: "/repo")
        #expect(result.isEmpty)
        #expect(sentMethods == ["initialize"])
        #expect(createdClient?.writeLine == nil)
    }

    @Test func aggregatesWorktreesAndPaginatesEndToEndThroughFakeACPBackend() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_767_225_600)
        let seeded: [FakeACPServer.SeededSession] = [
            FakeACPServer.SeededSession(
                id: "s-main-1",
                cwd: "/tmp/repo",
                title: "Main older",
                updatedAt: baseDate.addingTimeInterval(60)
            ),
            FakeACPServer.SeededSession(
                id: "s-main-2",
                cwd: "/tmp/repo",
                title: "Main newer",
                updatedAt: baseDate.addingTimeInterval(180)
            ),
            FakeACPServer.SeededSession(
                id: "s-wt-1",
                cwd: "/tmp/repo/.wt/branch",
                title: "Worktree newest",
                updatedAt: baseDate.addingTimeInterval(300)
            ),
            FakeACPServer.SeededSession(
                id: "s-unrelated",
                cwd: "/tmp/other-project",
                title: "Other repo",
                updatedAt: baseDate.addingTimeInterval(600)
            )
        ]

        let loader = AntigravityResumableSessions(
            clientFactory: {
                FakeACPBackend.makeClient(
                    knobs: FakeACPKnobs(scenario: .default),
                    seededSessions: seeded,
                    listPageSize: 1
                )
            },
            worktreesProvider: { repoPath in
                #expect(repoPath == "/tmp/repo")
                return ["/tmp/repo", "/tmp/repo/.wt/branch"]
            }
        )

        let sessions = try await loader.load(workingDirectory: "/tmp/repo", repoPath: "/tmp/repo")
        #expect(sessions.map(\.sessionID) == ["s-wt-1", "s-main-2", "s-main-1"])
        #expect(sessions.map(\.displayTitle) == ["Worktree newest", "Main newer", "Main older"])
    }

    @Test func offlineDebugStoreSurfacesPriorFakeSessionsInResumeLoader() async throws {
        let store = FakeACPDebugStore()
        let knobs = FakeACPKnobs(scenario: .default)

        let writerClient = FakeACPBackend.makeClient(knobs: knobs, store: store)
        defer { writerClient.stop() }

        _ = try await writerClient.request("initialize", params: ACPRPC.initializeParams())
        let created = try await writerClient.request("session/new", params: ACPRPC.sessionNewParams(cwd: "/tmp/offline-proj"))
        let sessionID = try #require(created["sessionId"]?.stringValue)
        _ = try await writerClient.request("session/prompt", params: ACPRPC.sessionPromptParams(
            sessionID: sessionID,
            prompt: [.object(["type": .string("text"), "text": .string("Add dark mode support")])]
        ))
        writerClient.stop()

        let loader = AntigravityResumableSessions(
            clientFactory: { FakeACPBackend.makeClient(knobs: knobs, store: store) },
            worktreesProvider: { _ in [] }
        )
        let listed = try await loader.load(workingDirectory: "/tmp/offline-proj", repoPath: nil)
        #expect(listed.count == 1)
        #expect(listed[0].sessionID == sessionID)
        #expect(listed[0].displayTitle == "Add dark mode support")
        #expect(listed[0].workingDirectory == "/tmp/offline-proj")
    }

    @Test func stopCancelsInFlightLoadAndClosesClient() async {
        var didReceiveInitialize = false
        var createdClient: ACPClient?

        let loader = AntigravityResumableSessions(
            clientFactory: {
                let client = ACPClient { line in
                    if case .serverRequest(_, "initialize", _)? = ACPRPC.decode(line: line) {
                        didReceiveInitialize = true
                    }
                    // Intentionally never reply so load stays suspended until stop().
                    return true
                }
                createdClient = client
                return client
            },
            worktreesProvider: { _ in [] }
        )

        let loadTask = Task {
            try await loader.load(workingDirectory: "/tmp/repo", repoPath: nil)
        }

        while !didReceiveInitialize {
            try? await Task.sleep(for: .milliseconds(5))
        }

        loader.stop()

        do {
            _ = try await loadTask.value
            Issue.record("expected load() to throw CancellationError after stop()")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(createdClient?.writeLine == nil)
    }
}
