import SwiftUI

/// The web tabs' Claude sign-in, under their Labs switch.
struct WebSignInRow: View {
    @State private var actions = WebSignInActions()
    @State private var confirmsClear = false

    private var jar: WebCookieJar { .shared }

    private var status: String {
        switch jar.isSignedInToClaude {
        case true?: jar.isSaved ? "Signed in. Kept in your Keychain." : "Signed in until you quit Plume"
        case false?: "Signed out"
        case nil: "Checking…"
        }
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: Spacing.xs) {
                if actions.canImport {
                    Button("Import from Firefox", action: importSignIn)
                        .plumeID(AccessibilityID.labsWebImportSignInButton, value: actions.error ?? status, invoke: importSignIn)
                        .disabled(actions.isWorking)
                        .help("Copies only your claude.ai sign-in")
                }
                Button("Clear Web Data", action: askToClear)
                    .plumeID(AccessibilityID.labsWebClearSignInButton, invoke: askToClear)
                    .disabled(actions.isWorking)
                    .confirmationDialog("Clear all web tab data?", isPresented: $confirmsClear) {
                        Button("Clear", role: .destructive, action: actions.clear)
                            .plumeID(AccessibilityID.labsWebConfirmClearButton, invoke: {
                                confirmsClear = false
                                actions.clear()
                            })
                    } message: {
                        Text("Signs web tabs out of every site. Your browser stays signed in.")
                    }
            }
        } label: {
            Text("Claude sign-in")
            Text(status)
            if let error = actions.error { Text(error) }
        }
        .task {
            await actions.checkAvailability()
            await jar.restore()
        }
    }

    private func importSignIn() { actions.importFromFirefox() }
    private func askToClear() { confirmsClear = true }
}
