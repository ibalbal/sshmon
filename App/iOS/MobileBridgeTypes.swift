import SSHMonCore
import Foundation
import SSHMonShared

public struct MobileAuthBundle: Codable, Equatable, Sendable {
    public var serverUrl: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Int64
    public var serverPublicKey: String?
    public var deviceName: String?
    public var user: MeshUserInfo
    public var status: MeshDaemonStatus?
}

public enum MobileBridgeError: Error, LocalizedError, Equatable, Sendable {
    case message(String)
    case totpRequired(String)

    public var errorDescription: String? {
        switch self {
        case .message(let msg), .totpRequired(let msg):
            return msg
        }
    }
}
