import CryptoKit
import Foundation

/// What a `plume` request shows to prove which tab it came from. A tab ID is
/// no proof, since `plume agent list` prints them all. `docs/cli.md` says what
/// this does and doesn't protect against.
nonisolated enum CLITabSecret {
    enum Holder: Equatable {
        case tab
        /// A subagent, whose `PLUME_TAB_ID` names the tab hosting it.
        case subagent
    }

    /// Lives as long as the app does, and every process given a secret ends with it.
    private static let key = SymmetricKey(size: .bits256)

    static func secret(for tabID: UUID, holder: Holder) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message(tabID, holder), using: key)).base64EncodedString()
    }

    /// Who holds `secret`, or nil if it isn't one of `tabID`'s.
    static func holder(of secret: String?, for tabID: UUID) -> Holder? {
        guard let code = secret.flatMap({ Data(base64Encoded: $0) }) else { return nil }
        return [Holder.tab, .subagent].first {
            HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: message(tabID, $0), using: key)
        }
    }

    private static func message(_ tabID: UUID, _ holder: Holder) -> Data {
        Data("\(holder == .subagent ? "subagent" : "tab"):\(tabID.uuidString)".utf8)
    }
}
