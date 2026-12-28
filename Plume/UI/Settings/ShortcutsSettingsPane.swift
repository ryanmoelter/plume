import AppKit
import SwiftUI

struct ShortcutsSettingsPane: View {
    @State private var settings = AppSettings.shared
    /// The last chord a recorder refused, shown under its action until the
    /// next assignment or reset.
    @State private var refusal: (action: ShortcutAction, shortcut: MenuShortcut)?

    var body: some View {
        Form {
            Section {
                Picker(selection: $settings.composerSendKey) {
                    Text("⌘Return").tag(ComposerSendKey.commandReturn)
                    Text("Return").tag(ComposerSendKey.returnKey)
                } label: {
                    Text("Send message with")
                    Text("⇧Return always enters a new line")
                        .foregroundStyle(.secondary)
                }
                .plumeID(AccessibilityID.composerSendKeyPicker)

                Toggle("Esc stops the current turn", isOn: $settings.escapeInterruptsTurn)
                    .plumeID(
                        AccessibilityID.escapeInterruptsTurnToggle,
                        value: settings.escapeInterruptsTurn ? "on" : "off",
                        invoke: { settings.escapeInterruptsTurn.toggle() }
                    )
            } header: {
                Text("Chat")
            }

            Section {
                ForEach(ShortcutAction.menuActions) { action in
                    recorderRow(action)
                }

                Button("Reset all") {
                    settings.shortcutBindings.resetAll()
                    refusal = nil
                }
                    .plumeID(AccessibilityID.shortcutResetAllButton)
            } header: {
                Text("Keyboard shortcuts")
            }

            if settings.labsWebTabsEnabled {
                Section {
                    ForEach(ShortcutAction.webTabActions) { action in
                        recorderRow(action)
                    }
                } header: {
                    Text("Web tabs")
                }
            }

            Section {
                ForEach(ShortcutAction.composerFormattingActions) { action in
                    recorderRow(action)
                }
            } header: {
                Text("Composer formatting")
            }

            Section {
                Toggle("Intercept Plume keyboard shortcuts", isOn: $settings.keepsPlumeShortcutsOnMac)
                    .help("When on, Plume's own ⌘ shortcuts stay with Plume while a device tab has focus. Other ⌘ chords go to the device.")
                    .plumeID(
                        AccessibilityID.devicesKeepShortcutsToggle,
                        value: String(settings.keepsPlumeShortcutsOnMac),
                        setValue: { settings.keepsPlumeShortcutsOnMac = ($0 == "true" || $0 == "1") }
                    )
            } header: {
                Text("Devices")
            }
        }
        .formStyle(.grouped)
    }

    private func recorderRow(_ action: ShortcutAction) -> some View {
            LabeledContent {
                HStack(spacing: Spacing.xs) {
                    ShortcutRecorder(shortcut: settings.shortcutBindings[action]) { shortcut in
                        assign(shortcut, to: action)
                    }
                    .frame(width: 120, height: 22)
                    .plumeID(
                        AccessibilityID.shortcutRecorder,
                        label: action.label,
                        value: settings.shortcutBindings[action]?.displayName ?? "Unassigned",
                        setValue: { chord in
                            guard let shortcut = MenuShortcut(displayName: chord) else { return }
                            assign(shortcut, to: action)
                        }
                    )

                    Button {
                        settings.shortcutBindings.reset(action)
                        refusal = nil
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!settings.shortcutBindings.isCustomized(action))
                    .plumeID(AccessibilityID.shortcutResetButton, label: action.label)
                }
            } label: {
                Text(action.label)
                if let refusal, refusal.action == action {
                    Text("\(refusal.shortcut.displayName) is reserved for Find")
                        .foregroundStyle(.secondary)
                }
            }
    }

    private func assign(_ shortcut: MenuShortcut, to action: ShortcutAction) {
        if settings.shortcutBindings.assign(shortcut, to: action) {
            refusal = nil
        } else {
            NSSound.beep()
            refusal = (action, shortcut)
        }
    }
}
