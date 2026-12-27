import AppKit
import SwiftUI

struct GeneralSettingsPane: View {
    @State private var settings = AppSettings.shared
    @State private var fullDiskAccessGranted = FullDiskAccess.isGranted
    @State private var appleIntelligenceTurnedOff = TaskTitleSummarizer.shared.isModelTurnedOff

    private static let taskTitlesCaption = "Uses Apple Intelligence securely on this Mac"
    private static let imageSplitCaption = "Also applies to videos"
    private static let terminalOutputCaption = "Saved only on this Mac, without colors, for up to 30 days. Turn this off to delete saved output."

    var body: some View {
        Form {
            Section {
                fullDiskAccessRow
                KeepAwakeHelperRow()
            } header: {
                Text("Permissions + helpers")
            }

            Section {
                Toggle("Confirm before quitting while an agent is working", isOn: $settings.confirmQuitWhileWorking)
                Toggle("Also confirm on logout, restart, or shutdown", isOn: $settings.confirmSystemInitiatedQuit)
            } header: {
                Text("Quit confirmation")
            }

            Section {
                Toggle("Notify when an agent needs you, like for a question or a permission", isOn: $settings.notifiesWhenNeeded)
                Toggle("Notify when an agent finishes its turn", isOn: $settings.notifiesOnTurnEnd)
            } header: {
                Text("Notifications")
            }

            Section {
                Toggle(isOn: $settings.summarizesTaskTitles) {
                    Text("Summarize the title of a task with several chats")
                    Text(Self.taskTitlesCaption)
                        .plumeID(AccessibilityID.settingsTaskTitlesCaption, value: Self.taskTitlesCaption)
                }
                .plumeID(
                    AccessibilityID.settingsSummarizeTaskTitlesToggle,
                    value: settings.summarizesTaskTitles ? "on" : "off",
                    invoke: { settings.summarizesTaskTitles.toggle() }
                )
                .disabled(appleIntelligenceTurnedOff)
            } header: {
                Text("Task titles")
            }

            linksSection

            Section {
                Toggle(isOn: $settings.restoresTerminalOutput) {
                    Text("Show a terminal's earlier output after Plume restarts")
                    Text(Self.terminalOutputCaption)
                        .plumeID(AccessibilityID.settingsRestoreTerminalOutputCaption, value: Self.terminalOutputCaption)
                }
                .plumeID(
                    AccessibilityID.settingsRestoreTerminalOutputToggle,
                    value: settings.restoresTerminalOutput ? "on" : "off",
                    invoke: { settings.restoresTerminalOutput.toggle() }
                )
                .onChange(of: settings.restoresTerminalOutput) { _, restores in
                    if !restores { TerminalHistoryStore.shared.deleteAll() }
                }
            } header: {
                Text("Terminals")
            }

            Section {
                HStack {
                    TextField("Worktree base path", text: worktreeBasePathBinding, prompt: Text(".plume/worktrees/"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                    Button("Choose…", action: chooseBasePath)
                    if settings.worktreeBasePath != nil {
                        Button("Reset") { settings.worktreeBasePath = nil }
                    }
                }
            } header: {
                Text("Worktree base path")
            }

            Section {
                LabeledContent("Import from cmux") {
                    Button("Import…", systemImage: "square.and.arrow.down") { requestImport(.cmux) }
                        .plumeID(AccessibilityID.settingsImportCmuxButton, invoke: { requestImport(.cmux) })
                }
                LabeledContent("Import from Orca") {
                    Button("Import…", systemImage: "square.and.arrow.down") { requestImport(.orca) }
                        .plumeID(AccessibilityID.settingsImportOrcaButton, invoke: { requestImport(.orca) })
                }
                LabeledContent("Import from Claude desktop app") {
                    Button("Import…", systemImage: "square.and.arrow.down") { requestImport(.claudeDesktop) }
                        .plumeID(AccessibilityID.settingsImportClaudeDesktopButton, invoke: { requestImport(.claudeDesktop) })
                }
            } header: {
                Text("Import")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            fullDiskAccessGranted = FullDiskAccess.isGranted
            appleIntelligenceTurnedOff = TaskTitleSummarizer.shared.isModelTurnedOff
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fullDiskAccessGranted = FullDiskAccess.isGranted
            appleIntelligenceTurnedOff = TaskTitleSummarizer.shared.isModelTurnedOff
        }
    }

    private var linksSection: some View {
        Section {
            if settings.labsWebTabsEnabled {
                Picker("Open artifact links", selection: $settings.artifactLinkOpening) {
                    ForEach(ArtifactLinkOpening.allCases) { Text($0.label).tag($0) }
                }
                .plumeID(
                    AccessibilityID.artifactLinkOpeningPicker,
                    value: settings.artifactLinkOpening.rawValue,
                    setValue: { raw in
                        guard let opening = ArtifactLinkOpening(rawValue: raw) else { return }
                        settings.artifactLinkOpening = opening
                    }
                )
            }
            Toggle(isOn: $settings.opensImageLinksInSplit) {
                Text("Open image links in a split tab")
                Text(Self.imageSplitCaption)
                    .plumeID(AccessibilityID.settingsImageSplitCaption, value: Self.imageSplitCaption)
            }
            .plumeID(
                AccessibilityID.settingsImageSplitToggle,
                value: settings.opensImageLinksInSplit ? "on" : "off",
                invoke: { settings.opensImageLinksInSplit.toggle() }
            )
            Toggle("Open markdown links in a split tab", isOn: $settings.opensMarkdownLinksInSplit)
                .plumeID(
                    AccessibilityID.settingsMarkdownSplitToggle,
                    value: settings.opensMarkdownLinksInSplit ? "on" : "off",
                    invoke: { settings.opensMarkdownLinksInSplit.toggle() }
                )
        } header: {
            Text("Links")
        } footer: {
            Text(linksHint)
                .foregroundStyle(.secondary)
        }
    }

    private var linksHint: String {
        let fileHint = "Hold ⌘ while clicking a file link to reveal it in Finder instead."
        guard settings.labsWebTabsEnabled else { return fileHint }
        return "\(settings.artifactLinkOpening.commandHint) \(fileHint)"
    }

    @ViewBuilder
    private var fullDiskAccessRow: some View {
        LabeledContent("Full Disk Access") {
            Text(fullDiskAccessGranted ? "Granted" : "Not granted")
                .foregroundStyle(fullDiskAccessGranted ? Color.secondary : Color.orange)
                .plumeID(AccessibilityID.fullDiskAccessStatus, value: fullDiskAccessGranted ? "Granted" : "Not granted")
            Button("Open System Settings…") {
                NSWorkspace.shared.open(FullDiskAccess.settingsURL)
            }
            .plumeID(AccessibilityID.fullDiskAccessManageButton)
        }
    }

    private func requestImport(_ source: ImportSource) {
        if !ImportRequest.shared.request(source) { NSSound.beep() }
    }

    private var worktreeBasePathBinding: Binding<String> {
        Binding(
            get: { settings.worktreeBasePath ?? "" },
            set: { settings.worktreeBasePath = $0.isEmpty ? nil : $0 }
        )
    }

    private func chooseBasePath() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.worktreeBasePath = url.path
    }
}
