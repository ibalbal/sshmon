#if os(macOS)
import Darwin
import Foundation
import SSHMonShared

public struct UnixSocketTransport: ConnectionTransport {
    private let socketPath: String
    private let stateDirectory: String?
    private let fdProvider: (@Sendable () throws -> Int32)?
    private let prepare: (@Sendable () async throws -> Void)?

    public init(
        socketPath: String = DaemonSocketPathResolver.resolvePath(),
        stateDirectory: String? = DaemonSocketPathResolver.defaultStateDirectoryPath(),
        prepare: (@Sendable () async throws -> Void)? = nil
    ) {
        self.socketPath = socketPath
        self.stateDirectory = stateDirectory
        self.fdProvider = nil
        self.prepare = prepare
    }

    package init(socketPath: String, fdProvider: @escaping @Sendable () throws -> Int32) {
        self.socketPath = socketPath
        self.stateDirectory = nil
        self.fdProvider = fdProvider
        self.prepare = nil
    }

    public func connect() async throws -> FileDescriptorStream {
        try Task.checkCancellation()
        try await prepare?()
        return try await connectOnBlockingQueue { try connectSocket() }
    }

    private func connectSocket() throws -> FileDescriptorStream {
        let fd = try fdProvider?() ?? Self.dialUnixSocket(socketPath: socketPath)
        guard fd >= 0 else { throw AirTTYSocketError.unavailable }
        guard Self.isSameUser(fd: fd) else {
            Darwin.close(fd)
            throw AirTTYSocketError.peerUIDMismatch
        }
        return try FileDescriptorStream(owning: fd, httpHeaders: tokenHeaders(), configured: fdProvider == nil)
    }

    private func tokenHeaders() -> [String: String] {
        // The macOS control socket is protected by its 0600 mode. netd only
        // creates this file when the control listener uses token authentication.
        guard let stateDirectory,
              let token = try? String(contentsOfFile: stateDirectory + "/control.token", encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty, token.utf8.count <= 128,
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { return [:] }
        return ["X-SSHMon-Control-Token": token]
    }

    package static func listeningPeerPID(socketPath: String) -> pid_t? {
        guard let fd = try? dialUnixSocket(socketPath: socketPath) else { return nil }
        defer { Darwin.close(fd) }

        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard isSameUser(fd: fd),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return nil }
        return pid
    }

    private static func isSameUser(fd: Int32) -> Bool {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        return getpeereid(fd, &peerUID, &peerGID) == 0 && peerUID == getuid()
    }

    private static func dialUnixSocket(socketPath: String) throws -> Int32 {
        guard DaemonSocketPathResolver.fitsSunPath(socketPath) else { throw AirTTYSocketError.invalidSocketPath }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            bytes.copyBytes(from: Array(socketPath.utf8) + [0])
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AirTTYSocketError(errno: errno) }
        do {
            try FileDescriptorStream.configure(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let error = AirTTYSocketError(errno: errno)
            Darwin.close(fd)
            throw error
        }
        return fd
    }
}
#endif
