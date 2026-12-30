import SwiftData
import SwiftUI

/// Shows whether the Mac is being held awake, everything holding it, and the
/// controls over that.
struct KeepAwakePanel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var coordinator = KeepAwakeCoordinator.shared
    @State private var settings = AppSettings.shared
    @Query private var tasks: [WorkTask]

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            LabeledContent("Keep awake") {
                KeepAwakeModeMenu(selection: $settings.keepAwakeMode)
            }

            summary
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            if settings.keepAwakeMode != .never, !coordinator.reasons.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.xxxs) {
                        ForEach(coordinator.reasons) { reason in
                            KeepAwakeReasonRow(reason: reason, title: title(for: reason)) {
                                Notifier.shared.pendingRoute = Notifier.Route(
                                    taskID: reason.taskID,
                                    tabID: reason.tabID
                                )
                                dismiss()
                            }
                        }
                    }
                }
                .frame(maxHeight: 180)
            }

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                Toggle("Keep awake for Remote Control", isOn: $settings.keepsAwakeForRemoteControl)
                    .help("Off, a session being driven remotely stops holding the Mac awake on its own.")
                Reveal(progress: showsBatteryRemoteControl ? 1 : 0) {
                    Toggle("Even while on battery", isOn: $settings.keepsAwakeForRemoteControlOnBattery)
                        .help("Off, a session being driven remotely stops holding the Mac awake on battery.")
                        .padding(.leading, 20)
                        .padding(.top, Spacing.xs)
                }
                .animation(.default, value: showsBatteryRemoteControl)
            }

            VStack(alignment: .leading, spacing: 0) {
                Toggle("Keep awake on battery", isOn: $settings.keepsAwakeOnBattery)
                    .help("Holding a Mac awake on battery drains it, and the system may ignore the request anyway.")
                Reveal(progress: settings.keepsAwakeOnBattery ? 1 : 0) {
                    Stepper(
                        batteryCutoffLabel,
                        value: $settings.keepAwakeBatteryCutoffPercent,
                        in: 0...100,
                        step: 5
                    )
                    .help("The hold releases once the battery drops to or below this percentage, unless it's charging.")
                    .padding(.top, Spacing.s)
                }
                .animation(.default, value: settings.keepsAwakeOnBattery)
            }

            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: $settings.keepsAwakeWithLidClosed) {
                    // Red because this is what turns the sidebar row red.
                    Text("Keep awake with the lid closed")
                        .foregroundStyle(lidToggleIsOn ? ChatRole.danger(for: colorScheme) : .primary)
                }
                .help(
                    "Only applies while \(AppIdentity.displayName) is holding the Mac awake, so on battery it "
                        + "also needs “Keep awake on battery”."
                )
                .plumeID(
                    AccessibilityID.keepAwakeLidToggle,
                    value: String(settings.keepsAwakeWithLidClosed),
                    setValue: { settings.keepsAwakeWithLidClosed = ($0 == "true" || $0 == "1") }
                )
                .disabled(!allowsLidToggle)
                .opacity(allowsLidToggle ? 1 : 0.5)

                Reveal(progress: settings.keepsAwakeWithLidClosed ? 1 : 0) {
                    LabeledContent("Allow sleep when temperature is") {
                        ThermalCutoffMenu(selection: $settings.lidClosedThermalCutoff)
                    }
                    .padding(.top, Spacing.s)
                }
                .animation(.default, value: settings.keepsAwakeWithLidClosed)
            }

            lidClose

            #if DEBUG
            Divider()
            Toggle("Show power debug info", isOn: $settings.showsKeepAwakeDebugReadout)
                .font(.caption)
            if settings.showsKeepAwakeDebugReadout {
                KeepAwakeDebugReadout(coordinator: coordinator)
            }
            #endif
        }
        .padding(Spacing.s)
        .frame(width: 340)
        .plumeID(AccessibilityID.keepAwakePanel)
        .onAppear { coordinator.verifyLidHelper() }
    }

    private var showsBatteryRemoteControl: Bool {
        settings.keepsAwakeOnBattery && settings.keepsAwakeForRemoteControl
    }

    private var guidance: LidCloseGuidance {
        .resolve(
            mode: settings.keepAwakeMode,
            wantsLidClosed: settings.keepsAwakeWithLidClosed,
            override: coordinator.lidOverrideStatus,
            pausedForHeat: coordinator.lidOverridePausedForHeat
        )
    }

    @ViewBuilder
    private var lidClose: some View {
        let guidance = guidance
        let hasButton = !guidance.actions.isEmpty || guidance.change != nil
        if hasButton || guidance.note != nil {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if let note = guidance.note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(
                            guidance.isWarning
                                ? AnyShapeStyle(ChatRole.danger(for: colorScheme))
                                : AnyShapeStyle(Emphasis.secondary.textHierarchy)
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .plumeID(AccessibilityID.keepAwakeLidNote)
                }
                if hasButton {
                    HStack(spacing: Spacing.xs) {
                        SleepHelperButtons(actions: guidance.actions, change: guidance.change, namesHelper: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var allowsLidToggle: Bool {
        coordinator.lidOverrideStatus.allowsLidToggle(whileOn: settings.keepsAwakeWithLidClosed)
    }

    private var lidToggleIsOn: Bool {
        settings.keepsAwakeWithLidClosed && coordinator.lidOverrideStatus.canEngage
    }

    private var summary: Text {
        switch KeepAwakeSummary.resolve(
            mode: settings.keepAwakeMode,
            isHolding: coordinator.isHolding,
            override: coordinator.lidOverrideStatus,
            offReason: coordinator.offReason,
            hasReasons: !coordinator.reasons.isEmpty
        ) {
        case .mayNotSleep:
            Text("Your Mac may not sleep").bold().foregroundStyle(ChatRole.danger(for: colorScheme))
        case .keepingAwake:
            // Warning, like the sidebar row: the Mac staying up is worth knowing.
            Text("Keeping your Mac awake.").foregroundStyle(ChatRole.warning(for: colorScheme))
        case .off:
            Text("Keep Awake is off.").foregroundStyle(Emphasis.secondary.textHierarchy)
        case .canSleep(let reason):
            Text("\(Text("Your Mac can sleep").bold()) • \(reason)")
                .foregroundStyle(Emphasis.secondary.textHierarchy)
        }
    }

    private var batteryCutoffLabel: String {
        settings.keepAwakeBatteryCutoffPercent == 0
            ? "No battery cutoff"
            : "Allow sleep below \(settings.keepAwakeBatteryCutoffPercent)%"
    }

    /// Host-wide Remote Control reasons name the provider rather than whichever
    /// representative tab happened to sort first.
    static func remoteControlHostTitle(for session: (any AgentSession)?) -> String? {
        if session is CodexSession { return "Codex Remote Control" }
        if session is AntigravitySession { return "Antigravity Remote Control" }
        return nil
    }

    /// Falls back to the task's title, because a tab only has one once its
    /// agent has named the conversation.
    private func title(for reason: KeepAwakeReason) -> String {
        if reason.kind == .remoteControl,
           let hostTitle = Self.remoteControlHostTitle(
               for: AgentSessionManager.shared.existingSession(for: reason.tabID)
           ) {
            return hostTitle
        }
        if let tabTitle = TitleStore.shared.title(forTab: reason.tabID), !tabTitle.isEmpty {
            return tabTitle
        }
        guard let task = tasks.first(where: { $0.id == reason.taskID }) else { return "Untitled" }
        return TitleStore.shared.displayTitle(for: task)
    }
}

private struct KeepAwakeReasonRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let reason: KeepAwakeReason
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.xs) {
                icon
                    .frame(width: 16)
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(detail)
                    .font(.caption)
                    .emphasis(.subtle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                    .help(detail)
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.rowEdge)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .plumeID(AccessibilityID.keepAwakeReasonRow, label: title)
    }

    @ViewBuilder
    private var icon: some View {
        switch reason.kind {
        case .working(let status):
            StatusBadge(status: status)
        case .remoteControl:
            Image(systemName: StatusSymbol.remoteControl.name)
                .foregroundStyle(ChatRole.attention(for: colorScheme))
        case .backgroundTask(let kind, _, _, _):
            Image(systemName: kind.symbol.name)
                .foregroundStyle(ChatRole.attention(for: colorScheme))
        }
    }

    private var detail: String {
        switch reason.kind {
        case .working(.working): "Working"
        case .working(.planApproval): "Plan"
        case .working(.questionAsked): "Question"
        case .working(.permissionNeeded): "Permission"
        case .working(.needsTerminalInput): "Waiting"
        case .working: "Active"
        case .remoteControl: "Remote"
        case .backgroundTask(let kind, _, let tasks, let monitors) where tasks > 0 && monitors > 0:
            TaskActivityRow.backgroundWorkText(tasks: tasks, monitors: monitors) ?? kind.label
        case .backgroundTask(let kind, let description, _, _): description ?? kind.label
        }
    }
}
