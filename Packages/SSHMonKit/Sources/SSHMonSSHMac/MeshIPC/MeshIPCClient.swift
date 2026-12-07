#if os(macOS)
import Darwin
import Foundation
import SSHMonCore
import SSHMonShared

public struct MeshIPCClient: MeshIPCClientProtocol, Sendable {
    public static let maximumResponseBytes = 4 * 1_024 * 1_024
    public let socketPath: String
    private let connectionProvider: (@Sendable (TimeInterval) throws -> Int32)?

    public static func defaultSocketPath() -> String {
        DaemonSocketPathResolver.resolvePath()
    }

    public init(socketPath: String = MeshIPCClient.defaultSocketPath()) {
        self.socketPath = socketPath
        self.connectionProvider = nil
    }

    public init(socketPath: String = "/tmp/sm-mesh-test/control.sock",
                connectionProvider: @escaping @Sendable (TimeInterval) throws -> Int32) {
        self.socketPath = socketPath
        self.connectionProvider = connectionProvider
    }

    // MARK: - Contract Endpoints

    public func status(timeout: TimeInterval = 5) async throws -> MeshDaemonStatus {
        try await request(method: "GET", path: "/v1/status", body: Optional<EmptyBody>.none, timeout: timeout)
    }

    public func shutdown(timeout: TimeInterval = 2) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/shutdown", body: EmptyBody(), timeout: timeout)
    }

    public static func executablePath(forPID pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            String(decoding: UnsafeRawBufferPointer(ptr).prefix(Int(length)), as: UTF8.self)
        }
    }

    public static func isSSHMonNetdProcess(pid: pid_t) -> Bool {
        guard pid > 1, pid != getpid(), let path = executablePath(forPID: pid) else { return false }
        let lastComponent = (path as NSString).lastPathComponent
        return lastComponent.hasPrefix("sshmon-netd") || lastComponent.hasPrefix("airtty-netd")
    }

    /// Queries the kernel (`LOCAL_PEERPID` + `getpeereid`) for the PID of the same-UID
    /// `sshmon-netd` process listening on `socketPath`, even when the daemon predates `/v1/shutdown`.
    public static func resolveListeningDaemonPID(socketPath: String) -> pid_t? {
        guard !socketPath.isEmpty, !socketPath.contains("\0") else { return nil }
        var addr = sockaddr_un()
        let pathBytes = Array(socketPath.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            dest.copyBytes(from: pathBytes)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { return nil }

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == getuid() else {
            return nil
        }

        var peerPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0,
              isSSHMonNetdProcess(pid: peerPID) else {
            return nil
        }
        return peerPID
    }

    public func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
        try await loginWithTOTP(serverURL: serverURL, username: username, password: password, totpCode: nil, deviceName: deviceName, timeout: timeout)
    }

    public func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
        let cleanCode = totpCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = MeshDaemonAuthRequest(
            serverUrl: serverURL,
            username: username,
            password: password,
            totpCode: (cleanCode?.isEmpty == false) ? cleanCode : nil,
            deviceName: deviceName
        )
        return try await request(method: "POST", path: "/v1/auth/login", body: payload, timeout: timeout)
    }

    public func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
        let payload = MeshDaemonAuthRequest(serverUrl: serverURL, username: username, password: password, deviceName: deviceName)
        return try await request(method: "POST", path: "/v1/auth/register", body: payload, timeout: timeout)
    }

    public func logout(timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await request(method: "POST", path: "/v1/auth/logout", body: EmptyBody(), timeout: timeout)
    }

    public func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await request(method: "PUT", path: "/v1/self-policy", body: policy, timeout: timeout)
    }

    public func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval = 15) async throws -> MeshShareCodeInfo {
        try await request(method: "POST", path: "/v1/shares", body: createRequest, timeout: timeout)
    }

    public func revokeShare(shareID: String, timeout: TimeInterval = 15) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/shares/revoke", body: MeshRevokeShareRequest(shareId: shareID), timeout: timeout)
    }

    public func revokeGrant(grantID: String, timeout: TimeInterval = 15) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/grants/revoke", body: MeshRevokeGrantRequest(grantId: grantID), timeout: timeout)
    }

    public func redeemShare(serverURL: String, code: String, timeout: TimeInterval = 20) async throws -> MeshShareGrantInfo {
        let payload = MeshRedeemShareIPCRequest(serverUrl: serverURL, code: code)
        return try await request(method: "POST", path: "/v1/shares/redeem", body: payload, timeout: timeout)
    }

    public func pingPeer(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, preferCached: false, maxAgeMs: nil, timeout: timeout)
    }

    public func pingPeer(
        nodeID: String,
        preferCached: Bool,
        maxAgeMs: Int64? = nil,
        timeout: TimeInterval = 15
    ) async throws -> MeshPeerRuntimeStatus {
        let payload = MeshPingPeerRequest(
            nodeId: nodeID,
            preferCached: preferCached ? true : nil,
            maxAgeMs: preferCached ? maxAgeMs : nil
        )
        return try await request(method: "POST", path: "/v1/peers/ping", body: payload, timeout: timeout)
    }

    public func upgradePeerDirect(nodeID: String, timeout: TimeInterval = 10) async throws -> MeshPeerRuntimeStatus {
        try await request(method: "POST", path: "/v1/peers/upgrade", body: MeshPingPeerRequest(nodeId: nodeID), timeout: timeout)
    }

    public func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await request(method: "PUT", path: "/v1/net-prefs", body: prefs, timeout: timeout)
    }

    public func notifyNetworkChanged(timeout: TimeInterval = 5) async throws {
        let _: MeshOKResponse = try await request(method: "POST", path: "/v1/network-changed", body: EmptyBody(), timeout: timeout)
    }

    public func refreshPeers(timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await request(method: "POST", path: "/v1/peers/refresh", body: EmptyBody(), timeout: timeout)
    }

    public func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshApproveNodeRequest(nodeId: nodeID, approved: approved)
        return try await request(method: "POST", path: "/v1/nodes/approve", body: payload, timeout: timeout)
    }

    public func deletePeerNode(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshDeleteNodeRequest(nodeId: nodeID)
        return try await request(method: "POST", path: "/v1/nodes/delete", body: payload, timeout: timeout)
    }

    public func trustPeerKey(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let payload = MeshTrustPeerKeyRequest(nodeId: nodeID)
        return try await request(method: "POST", path: "/v1/peers/trust-key", body: payload, timeout: timeout)
    }

    public func reportSnapshots(_ reportRequest: MeshSnapshotReportRequest, timeout: TimeInterval = 10) async throws -> MeshSnapshotReportResponse {
        try await request(method: "POST", path: "/v1/snapshots/report", body: reportRequest, timeout: timeout)
    }

    public func createWatchToken(timeout: TimeInterval = 15) async throws -> MeshWatchTokenResponse {
        try await request(method: "POST", path: "/v1/watch/token", body: EmptyBody(), timeout: timeout)
    }

    public func probeHostSSH(port: Int = MeshHostSSHPort.defaultPort, timeout: TimeInterval = 5) async throws -> MeshHostSSHProbeResult {
        try await request(method: "GET", path: MeshHostSSHProbeResult.probePath(port: port), body: Optional<EmptyBody>.none, timeout: timeout)
    }

    public func listLocalForwards(peerNodeID: String? = nil, timeout: TimeInterval = 10) async throws -> [MeshLocalForwardStatus] {
        let trimmed = peerNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path: String
        if trimmed.isEmpty {
            path = "/v1/forwards"
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            path = "/v1/forwards?peer=\(encoded)"
        }
        let res: MeshLocalForwardsResponse = try await request(method: "GET", path: path, body: Optional<EmptyBody>.none, timeout: timeout)
        return res.forwards
    }

    public func startLocalForward(_ forwardRequest: MeshStartLocalForwardRequest, timeout: TimeInterval = 15) async throws -> MeshLocalForwardsResponse {
        try await request(method: "POST", path: "/v1/forwards/start", body: forwardRequest, timeout: timeout)
    }

    public func stopLocalForward(_ stopRequest: MeshStopLocalForwardRequest, timeout: TimeInterval = 10) async throws -> [MeshLocalForwardStatus] {
        let res: MeshLocalForwardsResponse = try await request(method: "POST", path: "/v1/forwards/stop", body: stopRequest, timeout: timeout)
        return res.forwards
    }

    public func hibernateDaemon(timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        let res: MeshHibernateStateResponse = try await request(method: "POST", path: "/v1/hibernate", body: EmptyBody(), timeout: timeout)
        return res.status
    }

    public func wakeDaemon(timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        let res: MeshHibernateStateResponse = try await request(method: "POST", path: "/v1/wake", body: EmptyBody(), timeout: timeout)
        return res.status
    }

    // MARK: - HTTP-over-Unix-Socket Transport

    struct EmptyBody: Encodable {}

    func request<Body: Encodable, Response: Decodable & Sendable>(
        method: String,
        path: String,
        body: Body?,
        timeout: TimeInterval
    ) async throws -> Response {
        let bodyData: Data?
        if let body {
            bodyData = try MeshJSON.makeEncoder().encode(body)
        } else {
            bodyData = nil
        }
        let socketHolder = SocketCancelBox()
        let sockPath = socketPath
        let customProvider = connectionProvider
        return try await SSHBlockingExecutor.run(onCancel: {
            socketHolder.cancel()
        }) {
            try Self.performSync(
                socketPath: sockPath,
                connectionProvider: customProvider,
                method: method,
                path: path,
                bodyData: bodyData,
                timeout: timeout,
                cancelBox: socketHolder
            )
        }
    }

    private static func performSync<Response: Decodable & Sendable>(
        socketPath: String,
        connectionProvider: (@Sendable (TimeInterval) throws -> Int32)?,
        method: String,
        path: String,
        bodyData: Data?,
        timeout: TimeInterval,
        cancelBox: SocketCancelBox
    ) throws -> Response {
        var yes: Int32 = 1
        let fd: Int32
        if let connectionProvider {
            fd = try connectionProvider(timeout)
            guard fd >= 0 else { throw MeshIPCError.daemonUnavailable }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            // On Darwin AF_UNIX sockets, setsockopt(SO_NOSIGPIPE) fails with EINVAL once
            // shutdown() or peer close() has occurred; apply it before exposing fd to cancelBox
            // and abort rather than sending on a SIGPIPE-armed descriptor.
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(fd)
                if cancelBox.wasCancelled { throw CancellationError() }
                throw MeshIPCError.daemonUnavailable
            }
            guard cancelBox.register(fd) else {
                Darwin.close(fd)
                throw CancellationError()
            }
        } else {
            guard !socketPath.isEmpty, !socketPath.contains("\0") else {
                throw MeshIPCError.invalidSocketPath
            }
            var addr = sockaddr_un()
            let pathBytes = Array(socketPath.utf8) + [0]
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
                throw MeshIPCError.invalidSocketPath
            }
            addr.sun_family = sa_family_t(AF_UNIX)
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of: &addr.sun_path) { dest in
                dest.copyBytes(from: pathBytes)
            }

            let rawFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard rawFD >= 0 else { throw MeshIPCError.daemonUnavailable }
            _ = fcntl(rawFD, F_SETFD, FD_CLOEXEC)
            guard setsockopt(rawFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(rawFD)
                throw MeshIPCError.daemonUnavailable
            }
            guard cancelBox.register(rawFD) else {
                Darwin.close(rawFD)
                throw CancellationError()
            }
            fd = rawFD

            let connectStatus = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if connectStatus != 0 {
                let err = errno
                cancelBox.closeIfNeeded()
                if cancelBox.wasCancelled { throw CancellationError() }
                if err == EACCES || err == EPERM { throw MeshIPCError.socketPermissionDenied }
                if err == ETIMEDOUT { throw MeshIPCError.timedOut }
                throw MeshIPCError.daemonUnavailable
            }
        }
        defer { cancelBox.closeIfNeeded() }

        let wholeSec = max(1, Int(timeout.rounded(.up)))
        var tv = timeval(tv_sec: wholeSec, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == getuid() else {
            throw MeshIPCError.peerUIDMismatch
        }

        var headerLines = [
            "\(method) \(path) HTTP/1.1",
            "Host: localhost",
            "Accept: application/json",
            "Connection: close"
        ]
        if let bodyData {
            headerLines.append("Content-Type: application/json")
            headerLines.append("Content-Length: \(bodyData.count)")
        }
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
        var wireRequest = Data(headerString.utf8)
        if let bodyData {
            wireRequest.append(bodyData)
        }
        if cancelBox.wasCancelled { throw CancellationError() }
        try sendAll(wireRequest, to: fd, cancelBox: cancelBox)

        var rawResponse = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count: Int = chunk.withUnsafeMutableBytes { buf in
                while true {
                    let n = Darwin.recv(fd, buf.baseAddress!, buf.count, 0)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count == 0 { break }
            if count < 0 {
                let err = errno
                if cancelBox.wasCancelled { throw CancellationError() }
                if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                    throw MeshIPCError.timedOut
                }
                throw MeshIPCError.daemonUnavailable
            }
            if rawResponse.count + count > maximumResponseBytes {
                throw MeshIPCError.responseTooLarge
            }
            rawResponse.append(contentsOf: chunk[0..<count])
        }

        let parsed = try parseHTTPResponse(rawResponse)
        if (200..<300).contains(parsed.statusCode) {
            do {
                return try MeshJSON.makeDecoder().decode(Response.self, from: parsed.body)
            } catch {
                throw MeshIPCError.decodingFailed(SSHOutputSanitizer.clean(error.localizedDescription))
            }
        } else {
            if let apiErr = try? JSONDecoder().decode(MeshAPIErrorResponse.self, from: parsed.body) {
                let cleaned = String(SSHOutputSanitizer.clean(apiErr.error).prefix(512))
                if apiErr.totpRequired {
                    throw MeshIPCError.totpRequired(
                        statusCode: parsed.statusCode,
                        message: cleaned.isEmpty ? "请输入两步验证码" : cleaned
                    )
                }
                if !apiErr.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw MeshIPCError.apiError(
                        statusCode: parsed.statusCode,
                        message: cleaned
                    )
                }
            }
            let fallback = String(decoding: parsed.body.prefix(512), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw MeshIPCError.apiError(
                statusCode: parsed.statusCode,
                message: fallback.isEmpty ? "请求失败（HTTP \(parsed.statusCode)）" : SSHOutputSanitizer.clean(fallback)
            )
        }
    }

    private static func sendAll(_ data: Data, to fd: Int32, cancelBox: SocketCancelBox) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    let err = errno
                    if cancelBox.wasCancelled { throw CancellationError() }
                    if err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT {
                        throw MeshIPCError.timedOut
                    }
                    throw MeshIPCError.daemonUnavailable
                }
                offset += n
            }
        }
    }
}

private final class SocketCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func register(_ descriptor: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        fd = descriptor
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        lock.unlock()
    }

    func closeIfNeeded() {
        lock.lock()
        let current = fd
        fd = -1
        lock.unlock()
        if current >= 0 {
            Darwin.close(current)
        }
    }
}
#endif
