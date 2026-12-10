#if os(macOS)
import Foundation

public enum InProcessSSHError: Error, LocalizedError, Equatable, Sendable {
    case backendUnavailable
    case bridgeError(String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .backendUnavailable:
            return "内建进程内 SSH 引擎尚未初始化。"
        case .bridgeError(let message):
            return message
        case .decodingFailed(let detail):
            return "无法解析内建 SSH 引擎响应：\(detail)"
        }
    }
}

public protocol SSHInProcessCoreBackend: Sendable {
    func initialize(stateDirectory: String) throws
    func meshCall(requestJSON: String) -> String
    func respondPrompt(promptID: String, approved: Bool) -> Bool
    func startCollector(requestJSON: String) -> Int64
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool
    func stopCollector(handle: Int64)
    func execScript(requestJSON: String) -> String
    func openSFTPFD(requestJSON: String) throws -> Int32
}

public final class SSHInProcessCoreRegistry: @unchecked Sendable {
    public static let shared = SSHInProcessCoreRegistry()

    private let lock = NSLock()
    private var storedBackend: (any SSHInProcessCoreBackend)?
    private var storedClientSSHBackend: (any SSHInProcessCoreBackend)?

    public init() {}

    /// Full in-process Mesh + SSH backend (used by MAS sandboxed builds and full-core unit test mocks).
    public var backend: (any SSHInProcessCoreBackend)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedBackend
        }
        set {
            lock.lock()
            storedBackend = newValue
            lock.unlock()
        }
    }

    /// Dedicated in-process client SSH/Monitor/SFTP/Forwards backend for macOS Direct builds
    /// while external `sshmon-netd` remains solely responsible for Mesh & inbound `allowHostPTY`.
    public var clientSSHBackend: (any SSHInProcessCoreBackend)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedClientSSHBackend
        }
        set {
            lock.lock()
            storedClientSSHBackend = newValue
            lock.unlock()
        }
    }

    public var effectiveSSHBackend: (any SSHInProcessCoreBackend)? {
        lock.lock()
        defer { lock.unlock() }
        return storedBackend ?? storedClientSSHBackend
    }

    public var isAvailable: Bool {
        backend != nil
    }

    public var isClientSSHAvailable: Bool {
        effectiveSSHBackend != nil
    }
}
#endif
