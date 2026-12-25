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
        let session = AgentSessionManager.shared.existingSession(for: tab.id)
        let running = session.flatMap { $0.hasExited ? nil : $0 }
        switch tab.provider {
        case .claudeCode:
            var modes: [PermissionMode?] = [AgentLauncher.launchPermissionMode(of: tab)]
            if let running {
                guard let running = running as? HeadlessSession else { self = .unknown; return }
                modes += [running.confirmedPermissionMode.known, HeadlessCommand.launchPermissionMode(running.permissionMode)]
            }
            self = Self.leastRestricted(modes.map(Self.init(claudeMode:)))
        case .codex:
            guard let running else {
                self.init(codexProfile: tab.permissionModeRaw ?? AgentLauncher.defaultCodexProfile(of: tab).id)
                return
            }
            guard let running = running as? CodexSession else { self = .unknown; return }
            var profiles = running.permissionProfilesInUse
            if let recorded = tab.permissionModeRaw { profiles.append(recorded) }
            self = Self.leastRestricted(profiles.map(Self.init(codexProfile:)))
        case .antigravity:
            self = .unknown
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
