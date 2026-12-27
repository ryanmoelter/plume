import Foundation

nonisolated struct LiveAgentCLIUpdates: AgentCLIUpdating {
    var run: @Sendable (String, Duration) async throws -> String = runCommand
    var fetch: @Sendable (URL) async throws -> Data = fetchRelease
    var claudeSettings: @Sendable (URL) throws -> Data? = { url in
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    @concurrent
    func check(_ provider: AgentProviderKind) async throws -> AgentCLIRelease {
        let probe = try await inspect(provider)
        if provider == .codex, AgentCLIVersion(probe.version)?.isPrerelease == true {
            throw ChildProcessError(message: "Check this Codex prerelease in your terminal. Plume can only check stable Codex releases.")
        }
        let path = URL(fileURLWithPath: probe.path).resolvingSymlinksInPath().path
        let package = provider == .claudeCode ? "@anthropic-ai/claude-code" : "@openai/codex"
        if provider != .antigravity, path.contains("/node_modules/\(package)/") {
            let channel = try provider == .claudeCode ? claudeChannel(at: probe.claudeConfig) : "latest"
            let url = URL(string: "https://registry.npmjs.org/\(package)/\(channel)")!
            let latest = try await Self.version(in: fetch(url), format: .version)
            let action = await npmAction(package: package, path: path, version: latest)
            return AgentCLIRelease(installed: probe.version, latest: latest, action: action)
        }
        let source = try await source(for: provider, probe: probe, path: path)
        let latest = try await Self.version(in: fetch(source.url), format: source.format)
        return AgentCLIRelease(installed: probe.version, latest: latest, action: source.action)
    }

    func update(_ provider: AgentProviderKind, release: AgentCLIRelease) async throws {
        guard release.isOutdated, case let .automatic(executable, arguments) = release.action,
              try await check(provider) == release else {
            throw ChildProcessError(message: "The installation or available update changed. Check for updates again.")
        }
        try Task.checkCancellation()
        _ = try await run("exec " + ([executable] + arguments).map(shellQuoted).joined(separator: " "), .seconds(300))
    }

    private struct Probe {
        let path: String
        let home: String
        let claudeConfig: String
        let codexHome: String
        let version: String
    }

    private func inspect(_ provider: AgentProviderKind) async throws -> Probe {
        // Separate the probe from login profile output, including version banners.
        let command = provider.cliCommand
        let script = """
        printf '\\nPLUME_CLI\\0%s\\0%s\\0%s\\0%s\\0' "$1" "$HOME" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "${CODEX_HOME:-$HOME/.codex}"
        case "$1" in /*) exec "$1" --version ;; esac
        """
        // Only the login shell knows whether a function or alias shadows the executable.
        let output = try await run("exec /bin/sh -c \(shellQuoted(script)) plume \"$(command -v \(command))\"", .seconds(15))
        let fields = output.components(separatedBy: "\nPLUME_CLI\0").last?.components(separatedBy: "\0") ?? []
        guard fields.count == 5, fields[0].hasPrefix("/") else {
            throw ChildProcessError(message: "Plume couldn’t resolve \(command) to an executable. Update \(provider.displayName) in your terminal or put the executable on PATH.")
        }
        guard fields[1].hasPrefix("/"),
              let version = fields[4].split(whereSeparator: \.isWhitespace).map(String.init).first(where: { AgentCLIVersion($0) != nil })
        else { throw ChildProcessError(message: "Couldn’t read the installed \(provider.displayName) version.") }
        return Probe(path: fields[0], home: fields[1], claudeConfig: fields[2], codexHome: fields[3], version: version)
    }

    private enum VersionFormat { case plainText, version, codexTag, antigravityCask }

    private struct Source {
        let url: URL
        let action: AgentCLIUpdateAction
        var format: VersionFormat = .version
    }

    private static func version(in data: Data, format: VersionFormat) throws -> String {
        let value: String
        if format == .plainText {
            value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let field = format == .codexTag ? "tag_name" : "version"
            let tag = object?[field] as? String ?? ""
            if format == .antigravityCask, let match = tag.wholeMatch(of: /([^,]+),[0-9]+/) {
                value = String(match.1)
            } else {
                value = format == .codexTag && tag.hasPrefix("rust-v") ? String(tag.dropFirst(6)) : tag
            }
        }
        guard AgentCLIVersion(value) != nil else {
            throw ChildProcessError(message: "The release server returned an invalid version.")
        }
        return value
    }

    private func source(for provider: AgentProviderKind, probe: Probe, path: String) async throws -> Source {
        let casks: [String] = switch provider {
        case .claudeCode: ["claude-code", "claude-code@latest"]
        case .codex: ["codex"]
        case .antigravity: ["antigravity-cli"]
        }
        if let cask = casks.first(where: { path.contains("/Caskroom/\($0)/") }) {
            return Source(
                url: URL(string: "https://formulae.brew.sh/api/cask/\(cask).json")!,
                action: .manual(command: "brew upgrade --cask \(cask)"),
                format: cask == "antigravity-cli" ? .antigravityCask : .version
            )
        }

        let manual = AgentCLIUpdateAction.manual(command: nil)
        let native = AgentCLIUpdateAction.automatic(executable: probe.path, arguments: ["update"])
        switch provider {
        case .claudeCode:
            let channel = try claudeChannel(at: probe.claudeConfig)
            let known = path.hasPrefix("\(probe.home)/.local/share/claude/versions/")
            return Source(
                url: URL(string: "https://downloads.claude.ai/claude-code-releases/\(channel)")!,
                action: known ? native : manual,
                format: .plainText
            )
        case .codex:
            var action = manual
            if path.hasPrefix("\(probe.codexHome)/packages/standalone/releases/"),
               let help = try? await run("exec \(shellQuoted(probe.path)) --help", .seconds(15)),
               help.split(separator: "\n").contains(where: { $0.split(whereSeparator: \.isWhitespace).first == "update" }) {
                action = native
            }
            return Source(
                url: URL(string: "https://releases.openai.com/codex/channels/latest")!,
                action: action,
                format: .codexTag
            )
        case .antigravity:
            #if arch(arm64)
            let platform = "darwin_arm64"
            #else
            let platform = "darwin_amd64"
            #endif
            return Source(
                url: URL(string: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/\(platform).json")!,
                action: path == "\(probe.home)/.local/bin/agy" ? native : manual
            )
        }
    }

    private func claudeChannel(at directory: String) throws -> String {
        let url = URL(fileURLWithPath: directory).appendingPathComponent("settings.json")
        guard let data = try claudeSettings(url) else { return "latest" }
        struct Settings: Decodable { let autoUpdatesChannel: String? }
        let channel = try JSONDecoder().decode(Settings.self, from: data).autoUpdatesChannel ?? "latest"
        guard channel == "stable" || channel == "latest" else {
            throw ChildProcessError(message: "Unrecognized Claude Code update channel.")
        }
        return channel
    }

    private func npmAction(package: String, path: String, version: String) async -> AgentCLIUpdateAction {
        // A different Node installation can own the current global prefix.
        let script = #"case "$1" in /*) printf '\n%s\n' "$1"; exec "$1" root --global ;; *) exit 1 ;; esac"#
        if let output = try? await run("exec /bin/sh -c \(shellQuoted(script)) plume \"$(command -v npm)\"", .seconds(15)) {
            let lines = output.split(separator: "\n").suffix(2).map(String.init)
            if lines.count == 2, lines[0].hasPrefix("/"), lines[1].hasPrefix("/"), lines[1].hasSuffix("/lib/node_modules"),
               path.hasPrefix(URL(fileURLWithPath: lines[1]).resolvingSymlinksInPath().path + "/\(package)/") {
                let prefix = URL(fileURLWithPath: lines[1]).deletingLastPathComponent().deletingLastPathComponent().path
                return .automatic(executable: lines[0], arguments: ["install", "--global", "--prefix", prefix, "\(package)@\(version)"])
            }
        }
        return .manual(command: nil)
    }

    private static func runCommand(_ command: String, timeout: Duration) async throws -> String {
        let result = try await ChildProcess.run(
            executable: "/bin/sh",
            arguments: ["-c", LoginShellCommand.wrap(command)],
            environment: LoginShellCommand.childEnvironment(overrides: [:]),
            workingDirectory: NSHomeDirectory(),
            timeout: timeout
        )
        if result.timedOut { throw ChildProcessError(message: "The command timed out.") }
        guard result.status == 0 else {
            let detail = result.stderr.split(separator: "\n").last.map { String($0.prefix(300)) }
            throw ChildProcessError(message: detail ?? "The command exited with status \(result.status).")
        }
        return result.stdout
    }

    private static func fetchRelease(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ChildProcessError(message: "Couldn’t fetch the available version from \(url.host ?? "the release server").")
        }
        return data
    }
}
