import SwiftUI

/// An agent tab before its first message: no `claude` process exists yet, so
/// the tab shows a native input. Submitting launches the agent.
struct AgentFirstMessageView: View {
    @Bindable var task: WorkTask
    let tab: TaskTab
    var isVisible = true
    var isFocused = true

    @Environment(\.colorScheme) private var colorScheme
    @State private var message = ""
    @State private var resumeSheetShown = false
    @FocusState private var inputFocused: Bool

    private var isLaunching: Bool {
        tab.provider == .codex && CodexTerminalMonitor.shared.isLaunching(tabID: tab.id)
    }

    private var canSend: Bool {
        !isLaunching && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && directoryExists
    }

    private var directoryExists: Bool {
        guard let path = TabDirectoryStore.shared.directory(for: tab) else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    var body: some View {
        VStack(spacing: Spacing.s) {
            Spacer()

            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)

            Text(isLaunching ? "Starting Codex…" : "Start a conversation")
                .font(.headline)

            VStack(spacing: Spacing.xs) {
                HStack(spacing: Spacing.s) {
                    WorkspacePickerView(tab: tab)
                    Spacer()
                    Group {
                        Button("Resume…") { resumeSheetShown = true }
                            .buttonStyle(.link)
                            .disabled(!directoryExists)
                            .help("Continue a past conversation in this folder")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: Spacing.xs) {
                    TextField("Message…", text: $message, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...6)
                        .focused($inputFocused)
                        .onSubmit(send)

                    Button("Send", action: send)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSend)
                }
                ComposerControlsRow(task: task, tab: tab, headlessSession: nil)
            }
            .disabled(isLaunching)
            .frame(maxWidth: 560)

            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeChrome.background(for: colorScheme) ?? Color.clear)
        .claimsPaneFocus(isVisible: isVisible, isFocused: isFocused) {
            inputFocused = true
        }
        .sheet(isPresented: $resumeSheetShown) {
            if let path = TabDirectoryStore.shared.directory(for: tab) {
                ResumeSessionSheet(
                    workingDirectory: path,
                    repoPath: tab.repoPath,
                    provider: tab.provider,
                    onSelect: resume
                )
            }
        }
    }

    private func send() {
        guard canSend else { return }
        AgentLauncher.launch(message: message, task: task, tab: tab)
        if tab.provider != .codex { message = "" }
    }

    /// Storing the ID is the whole resume: `TabContentView` swaps this view
    /// for `AutoResumingAgentTabView`, which launches `claude --resume`.
    private func resume(_ session: StoredSession) {
        guard !isLaunching else { return }
        if tab.agentSessionID != session.sessionID {
            TitleStore.shared.beginNewConversation(forTab: tab.id)
        }
        tab.agentSessionID = session.sessionID
        tab.sessionJSONLPath = tab.provider == .claudeCode ? session.transcriptPath : nil
    }
}
