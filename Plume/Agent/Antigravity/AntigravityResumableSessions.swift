import Foundation

/// A read-only ACP connection for the resume picker. Listing never takes
/// ownership of a conversation; only selecting one lets `AntigravitySession`
/// resume it via `session/load` (or `session/resume`).
@MainActor
final class AntigravityResumableSessions {
    enum DiscoveryError: Error, Equatable {
        case repeatedCursor
    }

    /// Caps pagination per directory so a misbehaving server cannot paginate forever.
    static let maxPagesPerDirectory = 50

    private let clientFactory: @MainActor () -> ACPClient
    private let worktreesProvider: (String) async -> [String]
    private var activeClient: ACPClient?

    init(
        clientFactory: (@MainActor () -> ACPClient)? = nil,
        worktreesProvider: ((String) async -> [String])? = nil
    ) {
        self.clientFactory = clientFactory ?? { ACPClient.makeDefaultClient() }
        self.worktreesProvider = worktreesProvider ?? { repoPath in
            await GitService.shared.worktrees(in: repoPath).map(\.path)
        }
    }

    func stop() {
        activeClient?.stop()
        activeClient = nil
    }

    func load(workingDirectory: String, repoPath: String?) async throws -> [StoredSession] {
        let worktrees = if let repoPath {
            await worktreesProvider(repoPath)
        } else {
            [String]()
        }
        try Task.checkCancellation()
        let directories = ResumableSessions.searchDirectories(
            workingDirectory: workingDirectory,
            worktreePaths: worktrees
        )

        activeClient?.stop()
        let client = clientFactory()
        activeClient = client
        defer {
            client.stop()
            if activeClient === client {
                activeClient = nil
            }
        }

        try client.start(
            workingDirectory: workingDirectory,
            environment: LoginShellCommand.sharedPlumeEnvironment()
        )

        return try await withTaskCancellationHandler {
            let initResult = try await client.request(
                "initialize",
                params: ACPRPC.initializeParams(
                    clientName: "plume",
                    clientTitle: AppIdentity.displayName
                )
            )
            let capabilities = ACPRPC.AgentCapabilities(initializeResult: initResult)
            guard capabilities.supportsList else {
                return []
            }
            return try await Self.loadPages(directories: directories) { params in
                try await client.request("session/list", params: params)
            }
        } onCancel: {
            Task { @MainActor in
                client.stop()
            }
        }
    }

    static func loadPages(
        directories: [String],
        maxPagesPerDirectory: Int = maxPagesPerDirectory,
        request: (JSONValue) async throws -> JSONValue
    ) async throws -> [StoredSession] {
        var sessionsByID: [String: StoredSession] = [:]
        let pageLimit = max(1, maxPagesPerDirectory)

        for directory in directories {
            var cursor: String?
            var seenCursors: Set<String> = []
            var pageCount = 0

            repeat {
                try Task.checkCancellation()
                pageCount += 1
                let params = ACPRPC.sessionListParams(cwd: directory, cursor: cursor)
                let result = try await request(params)
                let response = ACPRPC.SessionListResponse(json: result)

                for listed in response.sessions {
                    let candidate = storedSession(from: listed, fallbackDirectory: directory)
                    if let existing = sessionsByID[candidate.id] {
                        if shouldReplace(existing: existing, with: candidate) {
                            sessionsByID[candidate.id] = candidate
                        }
                    } else {
                        sessionsByID[candidate.id] = candidate
                    }
                }

                cursor = response.nextCursor
                if let cursor {
                    guard seenCursors.insert(cursor).inserted else {
                        throw DiscoveryError.repeatedCursor
                    }
                    if pageCount >= pageLimit {
                        break
                    }
                }
            } while cursor != nil
        }

        return sessionsByID.values.sorted { lhs, rhs in
            if lhs.lastModified != rhs.lastModified {
                return lhs.lastModified > rhs.lastModified
            }
            return lhs.sessionID < rhs.sessionID
        }
    }

    static func storedSession(
        from listed: ACPRPC.ListedSession,
        fallbackDirectory: String
    ) -> StoredSession {
        let resolvedCwd = listed.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return StoredSession(
            sessionID: listed.sessionID,
            transcriptPath: "",
            workingDirectory: resolvedCwd.isEmpty ? fallbackDirectory : resolvedCwd,
            title: listed.title,
            firstUserMessage: nil,
            lastModified: listed.updatedAt ?? .distantPast
        )
    }

    private static func shouldReplace(existing: StoredSession, with incoming: StoredSession) -> Bool {
        if incoming.lastModified != existing.lastModified {
            return incoming.lastModified > existing.lastModified
        }
        return existing.title == nil && incoming.title != nil
    }
}
