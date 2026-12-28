import Foundation

/// How much an agent may do without asking the user, for a message that would
/// reach it without a card. The least restricted of the modes it runs in, has
/// selected and would relaunch in counts.
nonisolated enum RecipientAccess: Equatable {
    case limited
    /// Claude Code's bypass or Codex's Full Access.
    case unrestricted
    case unknown
}

extension RecipientAccess {
    @MainActor init(of tab: TaskTab) {
        self = Self.leastRestricted(Self.inUse(by: tab))
    }

    /// Whether `tab`'s agent surely acts without asking the user already, so
    /// that a message from it gives it nothing by reaching another such agent.
    /// Every mode has to be unrestricted. Plume can't tell which mode an agent
    /// in a terminal is in. Codex in Full Access can still have to ask, and
    /// only a running session says which approval policy it has.
    @MainActor static func isSurelyUnrestricted(_ tab: TaskTab) -> Bool {
        guard tab.transport == .headless, inUse(by: tab).allSatisfy({ $0 == .unrestricted }) else { return false }
        guard tab.provider == .codex else { return true }
        let session = AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession
        return session?.messagesAnyAgentUnasked == true
    }

    /// One for each mode `tab` runs in, has selected or would relaunch in.
    /// Never empty.
    @MainActor private static func inUse(by tab: TaskTab) -> [RecipientAccess] {
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        let running = session.flatMap { $0.hasExited ? nil : $0 }
        switch tab.provider {
        case .claudeCode:
            var modes: [PermissionMode?] = [AgentLauncher.launchPermissionMode(of: tab)]
            if let running {
                guard let running = running as? HeadlessSession else { return [.unknown] }
                modes += [running.confirmedPermissionMode.known, HeadlessCommand.launchPermissionMode(running.permissionMode)]
            }
            return modes.map(Self.init(claudeMode:))
        case .codex:
            guard let running else {
                return [Self(codexProfile: tab.permissionModeRaw ?? AgentLauncher.defaultCodexProfile(of: tab).id)]
            }
            guard let running = running as? CodexSession else { return [.unknown] }
            var profiles = running.permissionProfilesInUse
            if let recorded = tab.permissionModeRaw { profiles.append(recorded) }
            return profiles.isEmpty ? [.unknown] : profiles.map(Self.init(codexProfile:))
        case .antigravity:
            return [.unknown]
        }
    }

    init(claudeMode: PermissionMode?) {
        self = switch claudeMode {
        case .bypassPermissions: .unrestricted
        case nil: .unknown
        default: .limited
        }
    }

    /// A custom profile can allow anything, so it counts as unknown.
    init(codexProfile: String?) {
        self = switch codexProfile {
        case AgentPermissionPreset.codexDangerFullAccess.id: .unrestricted
        case AgentPermissionPreset.codexWorkspace.id, AgentPermissionPreset.codexReadOnly.id: .limited
        default: .unknown
        }
    }

    static func leastRestricted(_ all: [RecipientAccess]) -> RecipientAccess {
        if all.contains(.unrestricted) { return .unrestricted }
        return all.isEmpty || all.contains(.unknown) ? .unknown : .limited
    }
}
