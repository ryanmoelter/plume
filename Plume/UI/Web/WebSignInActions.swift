import Foundation
import Observation

/// One control's changes to the web tabs' sign-ins, and why the last one failed.
@MainActor
@Observable
final class WebSignInActions {
    private(set) var canImport = false
    private(set) var isWorking = false
    private(set) var error: String?

    func checkAvailability() async {
        canImport = await Task.detached { FirefoxCookies.isInstalled() }.value
    }

    func importFromFirefox(then finish: @escaping @MainActor () -> Void = {}) {
        perform {
            // A sign-in the Keychain refused to save still works until quit.
            defer { if WebCookieJar.shared.isSignedInToClaude == true { finish() } }
            try await WebCookieJar.shared.importFromFirefox()
        }
    }

    func clear() {
        perform { try await WebCookieJar.shared.clear() }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        error = nil
        Task {
            defer { isWorking = false }
            do {
                try await action()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
