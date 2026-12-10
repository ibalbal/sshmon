import Foundation
import SSHMonCore

extension AirTTYConnError {
    @MainActor var connectionPresentationMessage: String {
        guard let reason = reason ?? (code == .policyDenied ? .notPermitted : nil) else {
            return message
        }
        let language = AppLanguageStore.shared
        switch reason {
        case .notPermitted:
            return language.tr("对方设备未授权你访问此功能")
        case .revoked:
            if let date = detail?.revokedAt {
                return String(format: language.tr("访问权限已被对方撤销（%@）"), date.formatted())
            }
            return language.tr("访问权限已被对方撤销")
        case .expired:
            if let date = detail?.expiresAt {
                return String(format: language.tr("访问权限已于 %@ 到期"), date.formatted())
            }
            return language.tr("访问权限已到期")
        case .deviceRemoved:
            return language.tr("此设备已从对方的网络中移除")
        case .unidentified:
            return language.tr("无法验证此设备的身份")
        }
    }
}
