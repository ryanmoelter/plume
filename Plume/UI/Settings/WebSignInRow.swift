import SwiftUI

/// The web tabs' Claude sign-in, under their Labs switch.
struct WebSignInRow: View {
    @State private var actions = WebSignInActions()

    private var jar: WebCookieJar { .shared }

    private var status: String {
        if let error = actions.error { return error }
        return switch jar.isSignedInToClaude {
        case true?: "Signed in. Kept in your Keychain."
        case false?: "Signed out"
        case nil: "Checking…"
        }
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if actions.canImport {
                    Button("Import from Firefox", action: importSignIn)
                        .plumeID(AccessibilityID.labsWebImportSignInButton, value: status, invoke: importSignIn)
                        .disabled(actions.isWorking)
                        .help("Copies only your claude.ai sign-in")
                }
                if jar.hasCookies {
                    Button("Clear Web Data", action: clear)
                        .plumeID(AccessibilityID.labsWebClearSignInButton, invoke: clear)
                        .disabled(actions.isWorking)
                        .help("Signs web tabs out of every site. Your browser stays signed in.")
                }
            }
        } label: {
            Text("Claude sign-in")
            Text(status)
        }
        .task {
            await actions.checkAvailability()
            await jar.restore()
        }
    }

    private func importSignIn() { actions.importFromFirefox() }
    private func clear() { actions.clear() }
}
