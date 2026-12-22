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

    func importFromFirefox() {
        perform { try await WebCookieJar.shared.importFromFirefox() }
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
                // Any other failure is the Keychain's, after the web tabs changed.
                if error is FirefoxCookies.Failure { return }
            }
            WebTabStore.shared.reloadClaudePages()
        }
    }
}
