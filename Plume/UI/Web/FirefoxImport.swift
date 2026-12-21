import Foundation
import Observation

/// One control's import of the Claude sign-in from Firefox.
@MainActor
@Observable
final class FirefoxImport {
    private(set) var isAvailable = false
    private(set) var isImporting = false
    private(set) var error: String?

    func checkAvailability() async {
        isAvailable = await Task.detached { FirefoxCookies.isInstalled() }.value
    }

    func run(then finish: @escaping @MainActor () -> Void = {}) {
        guard !isImporting else { return }
        isImporting = true
        error = nil
        Task {
            defer { isImporting = false }
            do {
                try await WebCookieJar.shared.importFromFirefox()
                finish()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
