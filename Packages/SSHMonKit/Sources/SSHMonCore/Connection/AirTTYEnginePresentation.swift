import SSHMonShared

public extension AirTTYEngineOptions {
    func supports(_ preference: AirTTYEnginePreference) -> Bool {
        switch preference {
        case .sshcore: sshcore.available
        case .openssh: openssh.available
        case .auto:
            switch auto.engine {
            case .sshcore: sshcore.available
            case .openssh: openssh.available
            case .netd: true
            case nil: false
            }
        }
    }
}

public extension AirTTYEngineReason {
    func localizedDescription(languageCode: String? = nil) -> String {
        let key = switch self {
        case .proxyJump: "SSH 配置使用未托管的 ProxyJump"
        case .fido2: "FIDO2 密钥"
        case .gssapi: "GSSAPI 认证"
        case .pkcs11: "PKCS#11 安全设备"
        case .proxyCommand: "当前平台无法执行 ProxyCommand"
        case .platformUnsupported: "当前平台不支持系统 OpenSSH"
        case .meshPeer: "Mesh 设备直连使用原生组网引擎"
        }
        return L10n.tr(key, languageCode: languageCode)
    }
}
