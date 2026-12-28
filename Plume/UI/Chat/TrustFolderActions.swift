import SwiftUI

/// The choices on a chat that `AgentLauncher` refused to start because Claude
/// Code doesn't trust `path`: trust it from here and retry, or answer the
/// CLI's own prompt in a terminal tab.
///
/// A folder too broad to trust (`ClaudeTrustStore.isTooBroadToGrant`) gets
/// only the terminal option.
struct TrustFolderActions: View {
    enum Layout {
        /// Centered under a full-pane message.
        case stacked
        /// Trailing a one-line error banner.
        case inline
    }

    let path: String
    var layout: Layout = .stacked
    /// Called only once the folder is trusted. Already trusted counts, for a
    /// user who answered the prompt in a terminal tab meanwhile.
    let onTrusted: () -> Void
    let onOpenTerminal: () -> Void
    /// Not offered in line beside Trust This Folder, which also starts the
    /// chat once the folder is trusted and leaves no room for a third button.
    var onRetry: (() -> Void)?

    @State private var isTrusting = false
    @State private var failure: String?

    private var isTooBroad: Bool { ClaudeTrustStore.isTooBroadToGrant(path) }

    private var displayPath: String { (path as NSString).abbreviatingWithTildeInPath }

    var body: some View {
        switch layout {
        case .stacked:
            VStack(spacing: Spacing.s) {
                Text(displayPath)
                    .font(.callout.monospaced())
                    .emphasis(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                if let message = failure ?? tooBroadMessage {
                    ChatNoticeRow(notice: ChatNotice(kind: .error, title: message, detail: nil))
                        .frame(maxWidth: 420)
                }
                buttons
            }
        case .inline:
            VStack(alignment: .trailing, spacing: Spacing.xs) {
                buttons
                Text(displayPath)
                    .font(.caption.monospaced())
                    .emphasis(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
                if let message = failure ?? tooBroadMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private var tooBroadMessage: String? {
        isTooBroad ? "Plume won't trust a folder this broad. Answer Claude Code's prompt in a terminal tab instead." : nil
    }

    private var buttons: some View {
        HStack(spacing: Spacing.s) {
            if !isTooBroad {
                Button("Trust This Folder", action: trust)
                    .buttonStyle(.borderedProminent)
                    .plumeID(AccessibilityID.chatTrustFolder, invoke: trust)
                    .disabled(isTrusting)
            }
            Button("Open Terminal Tab", action: onOpenTerminal)
                .plumeID(AccessibilityID.chatTrustOpenTerminal, invoke: onOpenTerminal)
            if let onRetry, layout == .stacked || isTooBroad {
                Button("Try Again", action: onRetry)
                    .plumeID(AccessibilityID.chatStartFailureRetry, invoke: onRetry)
            }
        }
    }

    private func trust() {
        guard !isTrusting, !isTooBroad else { return }
        isTrusting = true
        failure = nil
        let path = path
        Task {
            let error = await ClaudeTrustStore.grantTrustInBackground(to: path)
            isTrusting = false
            if let error {
                failure = error.errorDescription
            } else {
                onTrusted()
            }
        }
    }
}
