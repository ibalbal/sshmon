import Foundation
import SSHMonCore

extension AirTTYConnError {
    @MainActor var connectionPresentationMessage: String {
        guard let reason = reason ?? (code == .policyDenied ? .notPermitted : nil) else {
            return localizedDescription
        }
        return AirTTYConnectionText.denialMessage(reason, detail: detail)
    }
}
