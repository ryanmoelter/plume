import Foundation

/// The settings `wt` and `stack` share for one repository, as Settings ▸
/// Projects stores them. Every field is optional: nil means "not set here",
/// so the defaults row, then a derived fallback, decides.
///
/// An explicit empty `branchPrefix` is a value, not an absence: it means "no
/// prefix", and wins over the defaults row and the `user.email` fallback.
nonisolated struct ProjectSettings: Codable, Equatable, Sendable {
    /// Default: `origin/HEAD`, else `main`.
    var baseBranch: String?
    /// Default: the local part of `user.email`, plus `/`.
    var branchPrefix: String?
    /// Default: sniffed from the origin URL.
    var forge: ForgeKind?
    /// Retired: the mode is global now (`NerdFontMode.userDefaultsKey`). Still
    /// decoded so old configurations load, and the defaults row's value is
    /// read once, to migrate it.
    var nerdFont: NerdFontMode?
    /// Worktree folder names (basenames, never branches) that refuse delete,
    /// rename and foreground. Default: none.
    var protectedWorktrees: [String]?
    /// CI checks whose perpetual pending shouldn't mask the rollup. Default:
    /// none.
    var ignoredPendingChecks: [String]?
    /// Linear workspaces (`orgID`s) tasks in this project see. Default: all.
    var linearOrgIDs: [String]?
    /// Where this project's pull request links open. Default: Plume with the Review lab on, GitHub otherwise.
    var pullRequestDestination: PullRequestDestination?
    /// Where this project's Linear issue links open. Default: Plume with the Issues lab on, Linear otherwise.
    var linearIssueDestination: LinearIssueDestination?

    init(
        baseBranch: String? = nil,
        branchPrefix: String? = nil,
        forge: ForgeKind? = nil,
        nerdFont: NerdFontMode? = nil,
        protectedWorktrees: [String]? = nil,
        ignoredPendingChecks: [String]? = nil,
        linearOrgIDs: [String]? = nil,
        pullRequestDestination: PullRequestDestination? = nil,
        linearIssueDestination: LinearIssueDestination? = nil
    ) {
        self.baseBranch = baseBranch
        self.branchPrefix = branchPrefix
        self.forge = forge
        self.nerdFont = nerdFont
        self.protectedWorktrees = protectedWorktrees
        self.ignoredPendingChecks = ignoredPendingChecks
        self.linearOrgIDs = linearOrgIDs
        self.pullRequestDestination = pullRequestDestination
        self.linearIssueDestination = linearIssueDestination
    }

    /// These settings over `fallback`: each non-nil field here wins, and a
    /// list replaces the fallback's list rather than adding to it.
    func overriding(_ fallback: ProjectSettings) -> ProjectSettings {
        ProjectSettings(
            baseBranch: baseBranch ?? fallback.baseBranch,
            branchPrefix: branchPrefix ?? fallback.branchPrefix,
            forge: forge ?? fallback.forge,
            nerdFont: nerdFont ?? fallback.nerdFont,
            protectedWorktrees: protectedWorktrees ?? fallback.protectedWorktrees,
            ignoredPendingChecks: ignoredPendingChecks ?? fallback.ignoredPendingChecks,
            linearOrgIDs: linearOrgIDs ?? fallback.linearOrgIDs,
            pullRequestDestination: pullRequestDestination ?? fallback.pullRequestDestination,
            linearIssueDestination: linearIssueDestination ?? fallback.linearIssueDestination
        )
    }
}

/// Every repository's settings plus the defaults row, keyed by the
/// repository's root path: the main worktree, or a bare repository's
/// `BareRepository.projectRoot`.
nonisolated struct ProjectsConfiguration: Codable, Equatable, Sendable {
    var defaults: ProjectSettings
    var repositories: [String: ProjectSettings]
    /// Nil means `.auto`.
    var reviewQueueOwnerPrefix: OwnerPrefixMode?

    init(
        defaults: ProjectSettings = ProjectSettings(),
        repositories: [String: ProjectSettings] = [:],
        reviewQueueOwnerPrefix: OwnerPrefixMode? = nil
    ) {
        self.defaults = defaults
        self.repositories = repositories
        self.reviewQueueOwnerPrefix = reviewQueueOwnerPrefix
    }

    /// The UserDefaults key, in the app's domain, holding this as JSON.
    static let userDefaultsKey = "projectsConfiguration"

    /// The repository's own settings over the defaults row. Fallbacks that
    /// need git (`user.email`, `origin/HEAD`, the origin URL) are applied by
    /// the caller.
    func settings(forRepository root: String) -> ProjectSettings {
        (repositories[root] ?? ProjectSettings()).overriding(defaults)
    }
}

nonisolated protocol ProjectSettingsSource {
    func load() -> ProjectsConfiguration
    func nerdFontMode() -> NerdFontMode
}

nonisolated extension ProjectSettingsSource {
    func nerdFontMode() -> NerdFontMode {
        NerdFontMode.global(stored: nil, legacyDefault: load().defaults.nerdFont)
    }
}

/// Reads the app's own UserDefaults domain, so the tool sees Settings ▸
/// Projects with the app closed. A debug or worktree build exports its own
/// bundle ID in `PLUME_BUNDLE_ID`; outside Plume the release ID applies.
nonisolated struct UserDefaultsProjectSettingsSource: ProjectSettingsSource {
    static let bundleIDEnvironmentKey = "PLUME_BUNDLE_ID"
    static let releaseBundleID = "com.ryanmoelter.Plume"

    var suiteName: String

    init(suiteName: String) {
        self.suiteName = suiteName
    }

    init(environment: [String: String]) {
        let bundleID = environment[Self.bundleIDEnvironmentKey] ?? ""
        self.init(suiteName: bundleID.isEmpty ? Self.releaseBundleID : bundleID)
    }

    /// The app's domain. UserDefaults refuses a suite named for the running
    /// app's own bundle, where the app keeps its values in its standard
    /// defaults.
    var defaults: UserDefaults? {
        suiteName == Bundle.main.bundleIdentifier ? .standard : UserDefaults(suiteName: suiteName)
    }

    /// An empty configuration when nothing is stored or it doesn't decode.
    func load() -> ProjectsConfiguration {
        guard let data = defaults?.data(forKey: ProjectsConfiguration.userDefaultsKey),
              let configuration = try? JSONDecoder().decode(ProjectsConfiguration.self, from: data)
        else { return ProjectsConfiguration() }
        return configuration
    }

    /// Falls back to the defaults row until the app has migrated it.
    func nerdFontMode() -> NerdFontMode {
        NerdFontMode.global(
            stored: defaults?.string(forKey: NerdFontMode.userDefaultsKey),
            legacyDefault: load().defaults.nerdFont
        )
    }
}

/// Whether a repository's name shows its owner, as in `owner/repo`.
nonisolated enum OwnerPrefixMode: String, Codable, CaseIterable, Sendable {
    /// Only while two of the names share a repository name under different
    /// owners.
    case auto
    case always
    case never

    /// GitHub names are case-insensitive, so `a/App` and `b/app` clash, and
    /// `A/app` and `a/app` are one repository.
    func showsOwner(amongNamesWithOwner names: [String]) -> Bool {
        switch self {
        case .always: return true
        case .never: return false
        case .auto:
            var owners: [String: Set<String>] = [:]
            for name in names {
                let parts = name.lowercased().split(separator: "/", maxSplits: 1)
                guard parts.count == 2 else { continue }
                owners[String(parts[1]), default: []].insert(String(parts[0]))
            }
            return owners.values.contains { $0.count > 1 }
        }
    }
}
