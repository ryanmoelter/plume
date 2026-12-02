import SwiftUI

/// Home's quick start: the chat composer on Home's own tab
/// (`HomeComposerTab`), plus a destination, sent as a new task's first
/// message.
struct HomeComposer: View, ThemedView {
    let model: HomeComposerModel
    /// False when the task could not start, so the composer puts the message
    /// back.
    let onSend: (ComposerHandOff.Message) async -> Bool

    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme
    private let home = HomeComposerTab.shared

    var body: some View {
        VStack(alignment: .leading, spacing: dimensions.panelContentInset) {
            GlassEffectContainer(spacing: 0) {
                composer
                    .glassEffect(glass, in: .rect(cornerRadius: dimensions.panelCornerRadius))
            }
            if let error = model.errorMessage {
                Text(error)
                    .font(typography.caption.font)
                    .foregroundStyle(colors.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, dimensions.composerFieldInset)
                    .plumeID(AccessibilityID.homeComposerError, value: error)
            }
        }
        .onChange(of: model.destination.projectPath, initial: true) { _, path in
            home.setDirectory(path)
        }
        .onChange(of: launchDefaultsKey, initial: true) {
            home.followDefaults()
        }
    }

    private var composer: some View {
        ChatComposer(
            task: home.task,
            tab: home.tab,
            focusRequests: model.focusRequests,
            suggestionDirection: .down,
            handOff: ComposerHandOff(
                placeholder: "Start a new task…",
                isReady: model.canStart,
                send: send,
                onExit: { home.mode.show(.read) }
            ),
            aboveField: AnyView(HomeDestinationPath(model: model))
        )
    }

    /// A failure shows only in write mode, so it switches there.
    private func send(_ message: ComposerHandOff.Message) async -> Bool {
        let started = await onSend(message)
        if !started { home.mode.show(.write) }
        return started
    }

    private var launchDefaultsKey: [String] {
        let settings = AppSettings.shared
        return [
            settings.defaultProvider.rawValue,
            settings.defaultAgentTransport.rawValue,
            settings.defaultCodexCollaborationMode.rawValue,
        ]
    }

    private var glass: Glass {
        ThemeChrome.background(for: colorScheme).map { Glass.regular.tint($0.opacity(0.5)) } ?? .regular
    }
}
