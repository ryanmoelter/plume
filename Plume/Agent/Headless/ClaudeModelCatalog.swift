import Foundation

/// Models Claude Code offers for the configuration in a working directory.
nonisolated struct ClaudeModelCatalog: Sendable {
    let models: [AgentModel]
    /// The model Claude Code recommends for the account, which a launch uses
    /// only when nothing configures another.
    let defaultModel: AgentModel?
    /// Each listed model's ID mapped to the model the CLI resolves it to.
    let resolvedIDs: [String: String]
    /// Keyed by resolved ID without its context suffix. Empty when the CLI
    /// reports no model's effort support.
    private let effortLevels: [String: [AgentEffort]]
    /// Nil when the CLI didn't answer `get_settings`.
    var launchSettings: LaunchSettings?

    /// What a launch without `--model` runs, from the `get_settings` reply.
    struct LaunchSettings: Equatable, Sendable {
        /// The merged `model` setting, as written ("opus[1m]").
        let configuredID: String?
        /// The model that runs, after every settings file and environment
        /// variable the CLI honors.
        let modelID: String

        init(configuredID: String?, modelID: String) {
            self.configuredID = configuredID
            self.modelID = modelID
        }

        init?(payload: [String: JSONValue]) {
            guard let modelID = payload["applied"]?["model"]?.stringValue, !modelID.isEmpty else { return nil }
            self.init(configuredID: payload["effective"]?["model"]?.stringValue, modelID: modelID)
        }
    }

    init?(payload: [String: JSONValue]) {
        guard let entries = payload["models"]?.arrayValue else { return nil }
        let defaultID = entries.first { $0["value"]?.stringValue == "default" }?["resolvedModel"]?.stringValue
        defaultModel = defaultID.flatMap { AgentModel.recognizing($0) }
        var ids: Set<String> = []
        var resolvedIDs: [String: String] = [:]
        models = entries.compactMap { value in
            guard let id = value["value"]?.stringValue, !id.isEmpty, id != "default",
                  (try? ModelEffortCommand.sanitizedToken(id)) != nil,
                  ids.insert(id).inserted else { return nil }

            let resolvedID = value["resolvedModel"]?.stringValue ?? id
            resolvedIDs[id] = resolvedID
            let model = AgentModel(unrecognizedID: resolvedID)
            let displayName = value["displayName"]?.stringValue
            let family = model.label.split(separator: " ").first.map(String.init)
            let namesVersion = displayName != family && displayName != id
            let label = namesVersion ? displayName ?? model.label : model.label
            return AgentModel(id: id, label: label)
        }
        self.resolvedIDs = resolvedIDs

        let reportsEffort = entries.contains { $0["supportsEffort"]?.boolValue == true }
        effortLevels = !reportsEffort ? [:] : Dictionary(
            entries.compactMap { value in
                guard let id = value["resolvedModel"]?.stringValue ?? value["value"]?.stringValue else { return nil }
                let supportsEffort = value["supportsEffort"]?.boolValue == true
                let levels = value["supportedEffortLevels"]?.arrayValue?
                    .compactMap { $0.stringValue.map(AgentEffort.init(rawValue:)) } ?? []
                let unnamed = supportsEffort ? AgentProviderKind.claudeCode.efforts : []
                return (Self.withoutContextSuffix(id), levels.isEmpty ? unnamed : levels)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Empty for a model that takes no effort, nil when the CLI didn't say.
    func effortLevels(for model: AgentModel) -> [AgentEffort]? {
        effortLevels[Self.withoutContextSuffix(resolvedID(for: model.id) ?? model.id)]
    }

    /// The first model listed for each family, in the CLI's order. The CLI
    /// lists a family's current version first and may list older ones beside
    /// it. Without any recognizable family, the first few models stand in.
    var currentModels: [AgentModel] {
        var families: Set<String> = []
        let current = models.filter { model in
            Self.family(ofID: resolvedIDs[model.id] ?? model.id).map { families.insert($0).inserted } ?? false
        }
        return current.isEmpty ? ModelCycle.topLevel(models) : current
    }

    /// "opus" for `claude-opus-5-6`, `us.anthropic.claude-opus-5-6-v1:0` and a
    /// bare `opus`. Nil for an ID that names no Claude model.
    static func family(ofID id: String) -> String? {
        let bare = withoutContextSuffix(id)
        if !bare.isEmpty, bare.allSatisfy(\.isLetter) { return bare }
        let words = bare.split { !$0.isLetter && !$0.isNumber }
        guard let claude = words.firstIndex(of: "claude") else { return nil }
        return words[words.index(after: claude)...].first { $0.allSatisfy(\.isLetter) }.map(String.init)
    }

    /// The model a listed ID or alias runs, `[1m]` or not. Nil when the
    /// catalog doesn't list it.
    func resolvedID(for id: String) -> String? {
        if let exact = resolvedIDs[id] { return exact }
        let bare = Self.withoutContextSuffix(id)
        return models.first { Self.withoutContextSuffix($0.id) == bare }.flatMap { resolvedIDs[$0.id] }
    }

    /// `model` under the versioned name the catalog gives what it runs, so
    /// `opus[1m]` reads "Opus 5.6".
    func labeled(_ model: AgentModel) -> AgentModel {
        let running = Self.withoutContextSuffix(resolvedID(for: model.id) ?? model.id)
        guard let entry = models.first(where: { resolvedIDs[$0.id].map(Self.withoutContextSuffix) == running })
        else { return model }
        return AgentModel(id: model.id, label: entry.label)
    }

    static func withoutContextSuffix(_ id: String) -> String {
        (id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id).lowercased()
    }

    @concurrent
    static func discover(in directory: String, requiresTrust: Bool = true) async -> ClaudeModelCatalog? {
        guard !requiresTrust || ClaudeTrustStore.isTrusted(directory),
              let initialize = StreamJSONEncoder.initialize(requestID: "models"),
              let getSettings = StreamJSONEncoder.getSettings(requestID: "settings") else { return nil }

        let (responses, continuation) = AsyncStream<ControlResponse>.makeStream()
        let process = AgentProcess(
            label: "claude model catalog",
            onLine: { line in
                guard case .controlResponse(let response) = StreamJSONDecoder.decode(line: line) else { return }
                continuation.yield(response)
            },
            onExit: { _, _ in continuation.finish() }
        )
        do {
            try process.start(
                arguments: ClaudeUsageRequest.arguments,
                workingDirectory: directory,
                environment: LoginShellCommand.plumeEnvironment,
                removingEnvironment: ClaudeUsageRequest.droppedEnvironmentKeys
            )
        } catch {
            return nil
        }

        defer { process.terminate() }
        guard process.send(line: initialize), process.send(line: getSettings) else { return nil }
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            continuation.finish()
        }
        defer { timeout.cancel() }
        var catalog: ClaudeModelCatalog?
        for await response in responses {
            switch response.requestID {
            case "models":
                guard !response.isError, let listed = ClaudeModelCatalog(payload: response.payload) else { return nil }
                catalog = listed
            case "settings":
                catalog?.launchSettings = response.isError ? nil : LaunchSettings(payload: response.payload)
                return catalog
            default:
                break
            }
        }
        return catalog
    }
}

/// What a chat with no chosen model runs on while Plume follows Claude Code.
nonisolated struct ClaudeStartingModel: Equatable, Sendable {
    let model: AgentModel
    /// What `set_model` takes to land on `model`. A configured alias stays an
    /// alias, because plan mode swaps `haiku` and `opusplan` but not the IDs
    /// they resolve to. `default` ignores the user's `model` setting, so it
    /// serves only when nothing configures one.
    let token: String

    /// `configuredID` is the user's own `model` setting, used when `catalog`
    /// is missing or lacks the CLI's answer.
    static func resolve(catalog: ClaudeModelCatalog?, configuredID: String?) -> ClaudeStartingModel? {
        guard let settings = catalog?.launchSettings else {
            guard let configuredID, configuredID != defaultToken else { return recommended(by: catalog) }
            let id = catalog?.resolvedID(for: configuredID) ?? configuredID
            return AgentModel.recognizing(id).map {
                ClaudeStartingModel(model: catalog?.labeled($0) ?? $0, token: configuredID)
            }
        }
        if settings.modelID == defaultToken { return recommended(by: catalog) }
        let model = AgentModel(unrecognizedID: settings.modelID)
        return ClaudeStartingModel(model: catalog?.labeled(model) ?? model, token: token(for: settings, in: catalog))
    }

    private static let defaultToken = "default"

    private static func recommended(by catalog: ClaudeModelCatalog?) -> ClaudeStartingModel? {
        catalog?.defaultModel.map { ClaudeStartingModel(model: $0, token: defaultToken) }
    }

    /// An environment variable can override the configured model, so a
    /// configured alias serves only when it names what runs. A full ID never
    /// does, because its `[1m]` can differ from that of the ID that runs.
    private static func token(for settings: ClaudeModelCatalog.LaunchSettings, in catalog: ClaudeModelCatalog?) -> String {
        let running = ClaudeModelCatalog.withoutContextSuffix(settings.modelID)
        guard let configured = settings.configuredID,
              ClaudeModelCatalog.withoutContextSuffix(configured) != running,
              let resolved = catalog?.resolvedID(for: configured),
              ClaudeModelCatalog.withoutContextSuffix(resolved) == running
        else { return settings.modelID }
        return configured
    }
}

@MainActor
@Observable
final class ClaudeModelCatalogStore {
    static let shared = ClaudeModelCatalogStore()
    private var catalogs: [String: ClaudeModelCatalog]
    @ObservationIgnored private var refreshedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let discover: Discover?

    typealias Discover = (_ directory: String, _ requiresTrust: Bool) async -> ClaudeModelCatalog?

    /// Nil in a test host, where asking `claude` would read the developer's settings.
    static var liveDiscover: Discover? {
        TestHost.isRunning ? nil : { await ClaudeModelCatalog.discover(in: $0, requiresTrust: $1) }
    }

    /// Plume's own folder, where no project's settings apply.
    static let userLevelDirectory = AppPaths.applicationSupport.appending(path: "usage")

    init(catalogs: [String: ClaudeModelCatalog] = [:], discover: Discover? = ClaudeModelCatalogStore.liveDiscover) {
        self.catalogs = catalogs
        self.discover = discover
    }

    /// Carries the user's own default, apart from any project's.
    var userLevelCatalog: ClaudeModelCatalog? { catalogs[Self.userLevelDirectory.path] }

    func refreshUserLevel(maximumAge: Duration = .zero) async {
        guard discover != nil else { return }
        try? FileManager.default.createDirectory(at: Self.userLevelDirectory, withIntermediateDirectories: true)
        await refresh(in: Self.userLevelDirectory.path, requiresTrust: false, maximumAge: maximumAge)
    }

    func catalog(in directory: String?) -> ClaudeModelCatalog? {
        directory.flatMap { catalogs[$0] }
    }

    /// A tab with no folder, or one not trusted yet, has no catalog of its own.
    func catalogOrUserLevel(in directory: String?) -> ClaudeModelCatalog? {
        catalog(in: directory) ?? userLevelCatalog
    }

    /// Skips a catalog refreshed within `maximumAge`.
    func refresh(in directory: String, requiresTrust: Bool = true, maximumAge: Duration = .zero) async {
        guard let discover else { return }
        if let task = pending[directory] {
            await task.value
            return
        }
        if let last = refreshedAt[directory], last.duration(to: .now) < maximumAge { return }
        let task = Task {
            if let catalog = await discover(directory, requiresTrust) {
                catalogs[directory] = catalog
            }
            refreshedAt[directory] = .now
            pending[directory] = nil
        }
        pending[directory] = task
        await task.value
    }
}
