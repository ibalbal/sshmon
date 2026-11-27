import Foundation

public enum SSHEngineMode: String, Codable, CaseIterable, Sendable, Hashable {
    case native
    case systemOpenSSH

    public var displayName: String {
        switch self {
        case .native: return "内建原生引擎"
        case .systemOpenSSH: return "系统 OpenSSH"
        }
    }

    public var subtitle: String {
        switch self {
        case .native:
            return "单连接多路复用，支持连接测试、2FA 验证码、端口转发与更低延迟。"
        case .systemOpenSSH:
            return "兼容 ~/.ssh/config、ProxyJump、硬件密钥与系统 ssh-agent。"
        }
    }
}
