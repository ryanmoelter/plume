import Foundation

/// One GraphQL request, sent whole as `gh api graphql --input`'s body so
/// nested input objects need no `-F` flag syntax.
nonisolated struct GitHubGraphQLRequest: Equatable, Sendable {
    var query: String
    var variables: [String: JSONValue]

    init(query: String, variables: [String: JSONValue] = [:]) {
        self.query = query
        self.variables = variables
    }

    func body() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Body(query: query, variables: variables))
    }

    private struct Body: Encodable {
        let query: String
        let variables: [String: JSONValue]
    }
}

/// A failed request, carrying GitHub's own message.
nonisolated struct GitHubGraphQLError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

nonisolated enum GitHubGraphQL {
    typealias Runner = @Sendable (GitHubGraphQLRequest) async throws -> Data

    /// Runs requests through `gh`, which owns auth and the host. The body
    /// goes through a temporary file rather than stdin, because `gh` runs
    /// under an interactive login shell whose startup files may read stdin.
    static func ghRunner(directory: String?, timeout: Duration = .seconds(30)) -> Runner {
        ghRunner(directory: { directory }, timeout: timeout)
    }

    /// Reads `directory` on every request, so a folder removed since falls
    /// back to the home directory instead of failing every call.
    static func ghRunner(directory: @escaping @Sendable () -> String?, timeout: Duration = .seconds(30)) -> Runner {
        { request in
            let directory = workingDirectory(directory())
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("plume-graphql-\(UUID().uuidString).json")
            try request.body().write(to: url, options: .atomic)
            defer { try? FileManager.default.removeItem(at: url) }
            return try await GHCommand.run(
                arguments: ["api", "graphql", "--input", url.path],
                in: directory,
                timeout: timeout
            )
        }
    }

    /// `gh` reads the host from the folder's remotes, so a task folder is
    /// preferred while it exists.
    static func workingDirectory(_ preferred: String?) -> String {
        var isDirectory: ObjCBool = false
        if let preferred, FileManager.default.fileExists(atPath: preferred, isDirectory: &isDirectory), isDirectory.boolValue {
            return preferred
        }
        return NSHomeDirectory()
    }

    /// Sends a request off the main actor and throws GitHub's message for a
    /// failed one.
    @concurrent
    static func send(_ request: GitHubGraphQLRequest, run: Runner) async throws -> Data {
        let data: Data
        do {
            data = try await run(request)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw GitHubGraphQLError(message: message(for: error))
        }
        try checkErrors(in: data)
        return data
    }

    @concurrent
    static func send<Response: Decodable & Sendable>(
        _ request: GitHubGraphQLRequest,
        decoding type: Response.Type,
        run: Runner
    ) async throws -> Response {
        let data = try await send(request, run: run)
        return try JSONDecoder().decode(Response.self, from: data)
    }

    static func checkErrors(in data: Data) throws {
        guard let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data),
              let errors = envelope.errors, !errors.isEmpty else { return }
        throw GitHubGraphQLError(message: errors.compactMap(\.message).joined(separator: "\n"))
    }

    /// GitHub's own words for a failed request. `gh` prints the response,
    /// `errors[]` included, on stdout and a GraphQL error as `gh: <message>`
    /// on stderr, where the login shell it runs under adds its own startup
    /// warnings.
    static func message(for error: Error) -> String {
        if let forge = error as? ForgeError,
           let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: forge.output),
           let messages = envelope.errors?.compactMap(\.message), !messages.isEmpty {
            return messages.joined(separator: "\n")
        }
        let raw = (error as? ForgeError)?.message ?? (error as? GitHubGraphQLError)?.message ?? error.localizedDescription
        return ghMessage(fromStandardError: raw)
    }

    /// The lines `gh` wrote itself: those it prefixes, or else every line
    /// that isn't a shell's `file:line: message` warning.
    static func ghMessage(fromStandardError text: String) -> String {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let prefixed = lines.compactMap { line -> String? in
            for prefix in ["gh: ", "GraphQL: "] where line.hasPrefix(prefix) { return String(line.dropFirst(prefix.count)) }
            return line.hasPrefix("HTTP ") ? line : nil
        }
        if !prefixed.isEmpty { return prefixed.joined(separator: "\n") }
        let kept = lines.filter { $0.firstMatch(of: shellWarning) == nil }
        return kept.isEmpty ? "gh failed with no message." : kept.joined(separator: "\n")
    }

    /// zsh's `name:line: message` and `name:command:line: message`, bash's
    /// `name: line N: message`, and a shell naming itself.
    nonisolated(unsafe) private static let shellWarning = /^(\S+?:(\w+:)?\d+: |\S+: line \d+: |(zsh|bash|sh): )/

    private struct ErrorEnvelope: Decodable {
        struct Entry: Decodable { let message: String? }
        let errors: [Entry]?
    }
}

nonisolated extension JSONValue {
    init(_ value: Int) { self = .number(Double(value)) }

    init(_ value: String?) { self = value.map(JSONValue.string) ?? .null }

    init(_ values: [String]) { self = .array(values.map(JSONValue.string)) }
}

nonisolated enum GitHubDate {
    static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        if let date = try? Date.ISO8601FormatStyle().parse(text) { return date }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)
    }
}
