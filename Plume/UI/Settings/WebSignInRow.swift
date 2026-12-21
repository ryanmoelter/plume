import SwiftUI

/// The web tabs' Claude sign-in, under their Labs switch.
struct WebSignInRow: View {
    @State private var importer = FirefoxImport()

    private var jar: WebCookieJar { .shared }

    private var status: String {
        if let error = importer.error { return error }
        return switch jar.isSignedInToClaude {
        case true?: "Signed in. Kept in your Keychain."
        case false?: "Signed out"
        case nil: "Checking…"
        }
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if importer.isAvailable {
                    Button("Import from Firefox", action: importSignIn)
                        .plumeID(AccessibilityID.labsWebImportSignInButton, value: status, invoke: importSignIn)
                        .disabled(importer.isImporting)
                        .help("Copies only your claude.ai sign-in")
                }
                if jar.isSignedInToClaude == true {
                    Button("Remove", action: clear)
                        .plumeID(AccessibilityID.labsWebClearSignInButton, invoke: clear)
                        .help("Removes every web tab sign-in from Plume. Your browser stays signed in.")
                }
            }
        } label: {
            Text("Claude sign-in")
            Text(status)
        }
        .task {
            await importer.checkAvailability()
            await jar.restore()
        }
    }

    private func importSignIn() { importer.run() }
    private func clear() { Task { await jar.clear() } }
}
