import Foundation
import Observation

nonisolated protocol AgentCLIUpdating: Sendable {
    func check(_ provider: AgentProviderKind) async throws -> AgentCLIRelease
    func update(_ provider: AgentProviderKind, release: AgentCLIRelease) async throws
}

nonisolated enum AgentCLIUpdateAction: Equatable, Sendable {
    case automatic(executable: String, arguments: [String])
    case manual(command: String?)
}

nonisolated struct AgentCLIRelease: Equatable, Sendable {
    let installed: String
    let latest: String
    let action: AgentCLIUpdateAction

    var isOutdated: Bool {
        guard let installed = AgentCLIVersion(installed), let latest = AgentCLIVersion(latest) else {
            return false
        }
        return installed.precedes(latest)
    }
}

nonisolated struct AgentCLIVersion: Sendable {
    private let core: [String]
    private let prerelease: [String]

    var isPrerelease: Bool { !prerelease.isEmpty }

    init?(_ version: String) {
        let text = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = text.wholeMatch(of: /v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*))?(?:\+[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)?/) else {
            return nil
        }
        core = [String(match.1), String(match.2), String(match.3)]
        prerelease = match.4?.split(separator: ".").map(String.init) ?? []
        guard !prerelease.contains(where: { $0.count > 1 && $0.hasPrefix("0") && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
    }

    func precedes(_ other: Self) -> Bool {
        for (left, right) in zip(core, other.core) where left != right {
            return Self.numericPrecedes(left, right)
        }
        if prerelease.isEmpty || other.prerelease.isEmpty {
            return !prerelease.isEmpty && other.prerelease.isEmpty
        }
        for (left, right) in zip(prerelease, other.prerelease) where left != right {
            let leftIsNumeric = left.allSatisfy(\.isNumber)
            let rightIsNumeric = right.allSatisfy(\.isNumber)
            if leftIsNumeric != rightIsNumeric { return leftIsNumeric }
            return leftIsNumeric ? Self.numericPrecedes(left, right) : left < right
        }
        return prerelease.count < other.prerelease.count
    }

    private static func numericPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.count == rhs.count ? lhs < rhs : lhs.count < rhs.count
    }
}

nonisolated struct AgentCLIUpdateState {
    var release: AgentCLIRelease?
    var isChecking = false
    var isUpdating = false
    var needsVerification = false
    var isUpdateFailure = false
    var error: String?
}

@MainActor
@Observable
final class AgentCLIUpdates {
    static let shared = makeShared()

    private(set) var states: [AgentProviderKind: AgentCLIUpdateState] = [:]
    private(set) var isChecking = false

    var pendingCount: Int {
        states.values.count { $0.release?.isOutdated == true }
    }

    var usesFakeBackend: Bool {
        #if DEBUG
        return backend is FakeAgentCLIUpdates
        #else
        return false
        #endif
    }

    @ObservationIgnored private let backend: any AgentCLIUpdating
    @ObservationIgnored private let installedProviders: @MainActor () async -> Set<AgentProviderKind>
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private(set) var refreshTask: Task<Void, Never>?
    @ObservationIgnored private(set) var updateTasks: [AgentProviderKind: Task<Void, Never>] = [:]

    init(
        backend: any AgentCLIUpdating,
        installedProviders: @escaping @MainActor () async -> Set<AgentProviderKind>
    ) {
        self.backend = backend
        self.installedProviders = installedProviders
    }

    isolated deinit {
        poller?.cancel()
    }

    func start() {
        guard poller == nil else { return }
        refresh()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(6 * 60 * 60)) } catch { return }
                guard let self else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        guard refreshTask == nil else { return }
        isChecking = true
        refreshTask = Task {
            let installed = await installedProviders()
            states = states.filter { installed.contains($0.key) || $0.value.isUpdating }
            await withTaskGroup(of: Void.self) { group in
                for provider in installed {
                    group.addTask { await self.check(provider) }
                }
            }
            isChecking = false
            refreshTask = nil
        }
    }

    func update(_ provider: AgentProviderKind) {
        guard let state = states[provider], !state.isChecking, !state.isUpdating,
              let release = state.release, release.isOutdated, case .automatic = release.action
        else { return }

        states[provider]?.isUpdating = true
        states[provider]?.isUpdateFailure = false
        states[provider]?.error = nil
        updateTasks[provider] = Task {
            var failure: String?
            if !state.needsVerification {
                do {
                    try await backend.update(provider, release: release)
                } catch {
                    states[provider]?.isUpdateFailure = true
                    failure = error.localizedDescription
                }
            }

            do {
                let refreshed = try await backend.check(provider)
                states[provider]?.release = refreshed
                states[provider]?.needsVerification = false
                if failure == nil, let installed = AgentCLIVersion(refreshed.installed),
                   let target = AgentCLIVersion(release.latest), installed.precedes(target) {
                    states[provider]?.isUpdateFailure = true
                    failure = "Version \(refreshed.installed) is still installed after the update."
                }
            } catch {
                if failure == nil {
                    states[provider]?.needsVerification = true
                    failure = error.localizedDescription
                }
            }
            states[provider]?.error = failure
            states[provider]?.isUpdating = false
            updateTasks[provider] = nil
        }
    }

    private func check(_ provider: AgentProviderKind) async {
        guard states[provider]?.isUpdating != true else { return }
        states[provider, default: .init()].isChecking = true
        states[provider]?.isUpdateFailure = false
        do {
            let release = try await backend.check(provider)
            states[provider]?.release = release
            states[provider]?.needsVerification = false
            states[provider]?.error = nil
        } catch {
            states[provider]?.error = error.localizedDescription
        }
        states[provider]?.isChecking = false
    }

    private static func makeShared() -> AgentCLIUpdates {
        #if DEBUG
        if let backend = FakeAgentCLIUpdates.fromEnvironment() {
            return AgentCLIUpdates(backend: backend) { Set(AgentProviderKind.allCases) }
        }
        #endif
        return AgentCLIUpdates(backend: LiveAgentCLIUpdates()) {
            TestHost.isRunning ? [] : await AgentCLIAvailability.shared.refresh()
        }
    }
}

#if DEBUG
actor FakeAgentCLIUpdates: AgentCLIUpdating {
    nonisolated enum Scenario: String, CaseIterable {
        case mixed
        case failure
        case manual
        case current
        case offline
    }

    private nonisolated enum Failure: LocalizedError {
        case offline
        case updateFailed
        case unavailable

        var errorDescription: String? {
            switch self {
            case .offline: "Could not reach the release service."
            case .updateFailed: "The update command exited with status 1."
            case .unavailable: "This installation cannot be updated automatically."
            }
        }
    }

    private let delay: Duration
    private var releases: [AgentProviderKind: AgentCLIRelease]
    private var failedChecks: Set<AgentProviderKind>
    private var failedUpdates: Set<AgentProviderKind>

    init(scenario: Scenario, delay: Duration = .zero) {
        self.delay = delay
        releases = [
            .claudeCode: .init(installed: "2.1.1", latest: "2.1.2", action: .automatic(
                executable: "/fake/bin/claude", arguments: ["update"]
            )),
            .codex: .init(installed: "0.80.0", latest: "0.81.0", action: .automatic(
                executable: "/fake/bin/npm", arguments: ["install", "-g", "@openai/codex"]
            )),
            .antigravity: .init(installed: "1.0.0", latest: "1.0.0", action: .manual(command: nil)),
        ]
        failedChecks = scenario == .offline ? Set(AgentProviderKind.allCases) : []
        failedUpdates = scenario == .failure ? [.claudeCode] : []
        switch scenario {
        case .mixed, .failure, .offline:
            break
        case .manual:
            releases[.claudeCode] = .init(installed: "2.1.2", latest: "2.1.2", action: .manual(command: nil))
            releases[.codex] = .init(installed: "0.80.0", latest: "0.81.0", action: .manual(
                command: "brew upgrade --cask codex"
            ))
            releases[.antigravity] = .init(installed: "1.0.0", latest: "1.1.0", action: .manual(command: nil))
        case .current:
            releases = releases.mapValues { .init(installed: $0.latest, latest: $0.latest, action: $0.action) }
        }
    }

    nonisolated static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> FakeAgentCLIUpdates? {
        guard let name = environment["PLUME_FAKE_CLI_UPDATES"], let scenario = Scenario(rawValue: name) else { return nil }
        let milliseconds = environment["PLUME_FAKE_CLI_UPDATE_DELAY_MS"].flatMap(Int.init) ?? 200
        return FakeAgentCLIUpdates(scenario: scenario, delay: .milliseconds(max(0, milliseconds)))
    }

    func check(_ provider: AgentProviderKind) async throws -> AgentCLIRelease {
        try await Task.sleep(for: delay)
        if failedChecks.remove(provider) != nil { throw Failure.offline }
        guard let release = releases[provider] else { throw Failure.unavailable }
        return release
    }

    func update(_ provider: AgentProviderKind, release: AgentCLIRelease) async throws {
        try await Task.sleep(for: delay)
        guard let current = releases[provider], current.isOutdated,
              case .automatic = current.action, current.action == release.action
        else { throw Failure.unavailable }

        if failedUpdates.remove(provider) != nil { throw Failure.updateFailed }
        releases[provider] = .init(installed: current.latest, latest: current.latest, action: current.action)
    }

    func failNextCheck(for provider: AgentProviderKind) {
        failedChecks.insert(provider)
    }
}
#endif
