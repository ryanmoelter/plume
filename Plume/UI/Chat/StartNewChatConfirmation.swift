import SwiftUI

/// Confirms Start New Chat for a chat whose only copy it would delete.
struct StartNewChatConfirmation: ViewModifier {
    let tab: TaskTab
    @Binding var isPresented: Bool
    /// Keeps the text in place while the dialog closes.
    @State private var closingMessage = ""

    static let title = "Start a new chat?"

    static func message(for tab: TaskTab) -> String {
        let deletion = "This deletes \(AppIdentity.displayName)'s saved copy of this conversation. It can't be recovered, so copy anything you need first."
        let unsent = TaskStore.unsentContent(of: tab)
        guard !unsent.text.isEmpty || !unsent.images.isEmpty else { return deletion }
        return deletion + " Anything Antigravity didn't answer goes back to the composer."
    }

    /// Whether the chat still can't be reopened. A relaunch can bring it back
    /// while the dialog is up.
    static func isOffered(for tab: TaskTab) -> Bool {
        let failure = AgentSessionManager.shared.existingSession(for: tab.id)?.startFailure
        return failure?.offersNewChat == true || failure?.remedy == .startNewChat
    }

    static func confirm(for tab: TaskTab) {
        guard isOffered(for: tab) else { return }
        TaskStore.startNewChat(tab)
    }

    func body(content: Content) -> some View {
        // Reads the whole chat, so only while the dialog shows it.
        let message = isPresented ? Self.message(for: tab) : closingMessage
        content
            .onChange(of: message) { closingMessage = message }
            .onChange(of: isPresented && !Self.isOffered(for: tab)) { _, isStale in
                if isStale { isPresented = false }
            }
            .confirmationDialog(Self.title, isPresented: $isPresented) {
                Button("Start New Chat", role: .destructive) { Self.confirm(for: tab) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(message)
            }
            // The dialog's buttons live in a sheet the control server cannot
            // reach, so these stand in for them while it is up.
            .plumeMenuItem(
                AccessibilityID.chatStartNewChatConfirm,
                value: isPresented ? message : nil, isPresent: isPresented
            ) {
                isPresented = false
                Self.confirm(for: tab)
            }
            .plumeMenuItem(AccessibilityID.chatStartNewChatCancel, isPresent: isPresented) {
                isPresented = false
            }
    }
}
