import Foundation

/// The permissions a child session starts in, and whether its parent may give
/// them without the user's approval.
nonisolated enum ChildSessionPermissions {
    /// What a session does without asking, and the name the user knows it by.
    struct Grant: Equatable {
        let access: AgentAccess
        let label: String

        init(_ mode: PermissionMode) {
            access = AgentAccess(mode)
            label = mode.label
        }

        /// Antigravity calls its asking mode Default.
        init(antigravity mode: PermissionMode) {
            self.init(
                access: AgentAccess(mode),
                label: mode == .manual ? AgentPermissionPreset.antigravityDefault.label : mode.label
            )
        }

        /// For a Codex session's running and selected settings. Settings Plume
        /// doesn't know, as a custom profile, count as asking for everything.
        init(strictestOf settings: [CodexAgentTools.CallerSettings?]) {
            self = settings.map(Grant.init(codex:)).min { $0.access < $1.access } ?? Grant(.manual)
        }

        private init(codex settings: CodexAgentTools.CallerSettings?) {
            let profile = settings?.profile
            guard let settings, let access = AgentAccess(codexProfile: profile),
                  let known = AgentPermissionPreset.codexPresets.first(where: { $0.id == profile })
            else {
                self.init(access: .asks, label: "a custom profile")
                return
            }
            let mayAskFirst = access == .unrestricted ? !settings.isFullAccessUnasked : settings.hasUnfamiliarPolicy
            self.init(
                access: mayAskFirst ? .asks : access,
                label: mayAskFirst ? "\(known.label) but may ask first" : known.label
            )
        }

        init(access: AgentAccess, label: String) {
            self.access = access
            self.label = label
        }
    }

    /// What a card or a permission prompt tells the user about the session it
    /// would start. The user's answer approves this and nothing looser.
    struct Terms: Equatable {
        let child: Grant
        let parent: Grant
        /// The line it shows, or nil when the child may do no more than its parent.
        let reason: String?

        /// `childKind` is what the line calls the child, such as "Codex subagent".
        init(child: Grant, parent: Grant, childKind: String = "session") {
            self.child = child
            self.parent = parent
            reason = reasonToAsk(child: child, parent: parent, childKind: childKind)
        }

        func covers(_ launch: Terms) -> Bool {
            launch.child.access <= child.access && (launch.reason == nil || launch.parent.access >= parent.access)
        }
    }

    /// How the user approved a start before it launches, if they did.
    enum Approval {
        case none
        case permissionPrompt(Terms)
        case card(Terms)
    }

    /// The mode a Claude Code child launches in: the one it asks for, else its
    /// parent's. Bypass becomes auto while the user hides it.
    static func mode(
        requested: PermissionMode?, parent: PermissionMode, showsBypassPermissions: Bool
    ) -> PermissionMode {
        let mode = requested ?? parent
        return mode == .bypassPermissions && !showsBypassPermissions ? .auto : mode
    }

    /// What a child of `provider` starts with. `mode` is a Claude Code child's.
    static func grant(for provider: AgentProviderKind, mode: PermissionMode) -> Grant {
        switch provider {
        case .claudeCode: Grant(mode)
        case .codex: Grant(access: .editsFolder, label: AgentPermissionPreset.codexWorkspace.label)
        case .antigravity: Grant(antigravity: .manual)
        }
    }

    /// Why the user is asked before `child` starts, or nil when it may do no
    /// more than `parent` without asking them.
    static func reasonToAsk(child: Grant, parent: Grant, childKind: String = "session") -> String? {
        guard child.access > parent.access else { return nil }
        return "The new \(childKind) would run in \(child.label). It could do more without asking you than this session, which is in \(parent.label)."
    }
}
