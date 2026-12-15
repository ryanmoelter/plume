import SwiftUI

/// The choices on a chat that `AgentLauncher` refused to start because Claude
/// Code doesn't trust `path`: trust it from here and retry, or answer the
/// CLI's own prompt in a terminal tab.
struct TrustFolderActions: View {
    enum Layout {
        /// Centered under a full-pane message, with the folder's path.
        case stacked
        /// Trailing a one-line error banner, which already names the folder.
        case inline
    }

    let path: String
    var layout: Layout = .stacked
    let onTrusted: () -> Void
    let onOpenTerminal: () -> Void
    var onRetry: (() -> Void)?

    @State private var isTrusting = false
    @State private var failure: String?

    var body: some View {
        switch layout {
        case .stacked:
            VStack(spacing: 12) {
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(.callout.monospaced())
                    .emphasis(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                if let failure {
                    ChatNoticeRow(notice: ChatNotice(kind: .error, title: failure, detail: nil))
                        .frame(maxWidth: 420)
                }
                buttons
            }
        case .inline:
            VStack(alignment: .trailing, spacing: 6) {
                buttons
                if let failure {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 12) {
            Button("Trust This Folder", action: trust)
                .buttonStyle(.borderedProminent)
                .plumeID(AccessibilityID.chatTrustFolder, invoke: trust)
                .disabled(isTrusting)
            Button("Open Terminal Tab", action: onOpenTerminal)
                .plumeID(AccessibilityID.chatTrustOpenTerminal, invoke: onOpenTerminal)
            if let onRetry {
                Button("Try Again", action: onRetry)
                    .plumeID(AccessibilityID.chatStartFailureRetry, invoke: onRetry)
            }
        }
    }

    private func trust() {
        guard !isTrusting else { return }
        isTrusting = true
        failure = nil
        let path = path
        Task {
            let error = await Task.detached { () -> ClaudeTrustStore.GrantError? in
                do throws(ClaudeTrustStore.GrantError) {
                    try ClaudeTrustStore.grantTrust(to: path)
                    return nil
                } catch {
                    return error
                }
            }.value
            isTrusting = false
            if let error {
                failure = error.errorDescription
            } else {
                onTrusted()
            }
        }
    }
}
