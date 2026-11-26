import Foundation
import Darwin

public enum MeshIPCError: Error, LocalizedError, Equatable, Sendable {
    case daemonUnavailable
    case socketPermissionDenied
    case invalidSocketPath
    case peerUIDMismatch
    case timedOut
    case malformedHTTPResponse
    case responseTooLarge
    case apiError(statusCode: Int, message: String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .daemonUnavailable:
            return "本地组网守护进程（sshmon-netd）尚未就绪。"
        case .socketPermissionDenied:
            return "无权访问本地组网控制通道。"
        case .invalidSocketPath:
            return "本地组网控制套接字路径无效。"
        case .peerUIDMismatch:
            return "本地组网守护进程身份校验未通过，已拒绝通信。"
        case .timedOut:
            return "与组网守护进程通信超时。"
        case .malformedHTTPResponse:
            return "组网守护进程返回了无效的响应格式。"
        case .responseTooLarge:
            return "组网守护进程响应超出安全大小限制。"
        case .apiError(_, let message):
            return message
        case .decodingFailed(let detail):
            return "无法解析组网数据：\(detail)"
        }
    }
}

public protocol MeshIPCClientProtocol: Sendable {
    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus
    func shutdown(timeout: TimeInterval) async throws
    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus
    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo
    func revokeShare(shareID: String, timeout: TimeInterval) async throws
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws
    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo
    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus
    func upgradePeerDirect(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus
    func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func notifyNetworkChanged(timeout: TimeInterval) async throws
    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus
    func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func trustPeerKey(nodeID: String, timeout: TimeInterval) async throws -> MeshDaemonStatus
    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse
    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse
}

public extension MeshIPCClientProtocol {
    func status() async throws -> MeshDaemonStatus {
        try await status(timeout: 5)
    }

    func shutdown(timeout: TimeInterval = 2) async throws {}

    func login(serverURL: String, username: String, password: String, deviceName: String) async throws -> MeshDaemonStatus {
        try await login(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: 20)
    }

    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval = 20) async throws -> MeshDaemonStatus {
        try await login(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: timeout)
    }

    func approveNode(nodeID: String, approved: Bool, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func trustPeerKey(nodeID: String, timeout: TimeInterval = 15) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func register(serverURL: String, username: String, password: String, deviceName: String) async throws -> MeshDaemonStatus {
        try await register(serverURL: serverURL, username: username, password: password, deviceName: deviceName, timeout: 20)
    }

    func logout() async throws -> MeshDaemonStatus {
        try await logout(timeout: 10)
    }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy) async throws -> MeshDaemonStatus {
        try await updateSelfPolicy(policy, timeout: 15)
    }

    func createShare(_ createRequest: MeshCreateShareRequest) async throws -> MeshShareCodeInfo {
        try await createShare(createRequest, timeout: 15)
    }

    func revokeShare(shareID: String) async throws {
        try await revokeShare(shareID: shareID, timeout: 15)
    }

    func revokeGrant(grantID: String) async throws {
        try await revokeGrant(grantID: grantID, timeout: 15)
    }

    func redeemShare(serverURL: String, code: String) async throws -> MeshShareGrantInfo {
        try await redeemShare(serverURL: serverURL, code: code, timeout: 20)
    }

    func pingPeer(nodeID: String) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, timeout: 15)
    }

    func upgradePeerDirect(nodeID: String, timeout: TimeInterval = 10) async throws -> MeshPeerRuntimeStatus {
        try await pingPeer(nodeID: nodeID, timeout: timeout)
    }

    func upgradePeerDirect(nodeID: String) async throws -> MeshPeerRuntimeStatus {
        try await upgradePeerDirect(nodeID: nodeID, timeout: 10)
    }

    func updateNetPreferences(_ prefs: MeshNetPreferences, timeout: TimeInterval = 10) async throws -> MeshDaemonStatus {
        try await status(timeout: timeout)
    }

    func updateNetPreferences(_ prefs: MeshNetPreferences) async throws -> MeshDaemonStatus {
        try await updateNetPreferences(prefs, timeout: 10)
    }

    func notifyNetworkChanged(timeout: TimeInterval = 5) async throws {}

    func refreshPeers() async throws -> MeshDaemonStatus {
        try await refreshPeers(timeout: 15)
    }

    func reportSnapshots(_ request: MeshSnapshotReportRequest) async throws -> MeshSnapshotReportResponse {
        try await reportSnapshots(request, timeout: 10)
    }

    func createWatchToken() async throws -> MeshWatchTokenResponse {
        try await createWatchToken(timeout: 15)
    }
}

public struct MeshIPCClient: MeshIPCClientProtocol, Sendable {
    public static let maximumResponseBytes = 4 * 1_024 * 1_024
    public let socketPath: String
    private let connectionProvider: (@Sendable (TimeInterval) throws -> Int32)?

    public init(socketPath: String) {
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
        return lastComponent.hasPrefix("sshmon-netd")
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
        try await request(method: "POST", path: "/v1/peers/ping", body: MeshPingPeerRequest(nodeId: nodeID), timeout: timeout)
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

    // MARK: - HTTP-over-Unix-Socket Transport

    private struct EmptyBody: Encodable {}

    private func request<Body: Encodable, Response: Decodable & Sendable>(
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
        let fd: Int32
        if let connectionProvider {
            fd = try connectionProvider(timeout)
            guard fd >= 0 else { throw MeshIPCError.daemonUnavailable }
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
                cancelBox.closeIfNeeded()
                let err = errno
                if err == EACCES || err == EPERM { throw MeshIPCError.socketPermissionDenied }
                if err == ETIMEDOUT { throw MeshIPCError.timedOut }
                throw MeshIPCError.daemonUnavailable
            }
        }
        defer { cancelBox.closeIfNeeded() }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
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
        try sendAll(wireRequest, to: fd)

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
                if cancelBox.wasCancelled { throw CancellationError() }
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == ETIMEDOUT {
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
            if let apiErr = try? JSONDecoder().decode(MeshAPIErrorResponse.self, from: parsed.body),
               !apiErr.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw MeshIPCError.apiError(
                    statusCode: parsed.statusCode,
                    message: String(SSHOutputSanitizer.clean(apiErr.error).prefix(512))
                )
            }
            let fallback = String(decoding: parsed.body.prefix(512), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw MeshIPCError.apiError(
                statusCode: parsed.statusCode,
                message: fallback.isEmpty ? "请求失败（HTTP \(parsed.statusCode)）" : SSHOutputSanitizer.clean(fallback)
            )
        }
    }

    private static func sendAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == ETIMEDOUT {
                        throw MeshIPCError.timedOut
                    }
                    throw MeshIPCError.daemonUnavailable
                }
                offset += n
            }
        }
    }

    static func parseHTTPResponse(_ raw: Data) throws -> (statusCode: Int, headers: [String: String], body: Data) {
        let separator = Data("\r\n\r\n".utf8)
        guard let sepRange = raw.range(of: separator) else {
            throw MeshIPCError.malformedHTTPResponse
        }
        let headerText = String(decoding: raw[..<sepRange.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw MeshIPCError.malformedHTTPResponse
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/1."),
              let statusCode = Int(statusParts[1]) else {
            throw MeshIPCError.malformedHTTPResponse
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let bodySlice = Data(raw[sepRange.upperBound...])
        let decodedBody: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            decodedBody = try decodeChunked(bodySlice)
        } else if let contentLength = headers["content-length"].flatMap(Int.init), contentLength >= 0 {
            guard bodySlice.count >= contentLength else {
                throw MeshIPCError.malformedHTTPResponse
            }
            decodedBody = Data(bodySlice.prefix(contentLength))
        } else {
            decodedBody = bodySlice
        }
        return (statusCode, headers, decodedBody)
    }

    private static func decodeChunked(_ data: Data) throws -> Data {
        let crlf = Data("\r\n".utf8)
        var cursor = data.startIndex
        let end = data.endIndex
        var output = Data()

        while cursor < end {
            guard let lineEnd = data.range(of: crlf, options: [], in: cursor..<end) else {
                throw MeshIPCError.malformedHTTPResponse
            }
            let sizeLine = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                throw MeshIPCError.malformedHTTPResponse
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                break
            }
            guard data.distance(from: cursor, to: end) >= chunkSize + 2 else {
                throw MeshIPCError.malformedHTTPResponse
            }
            let chunkEnd = data.index(cursor, offsetBy: chunkSize)
            if output.count + chunkSize > maximumResponseBytes {
                throw MeshIPCError.responseTooLarge
            }
            output.append(data[cursor..<chunkEnd])
            guard data[chunkEnd..<data.index(chunkEnd, offsetBy: 2)] == crlf else {
                throw MeshIPCError.malformedHTTPResponse
            }
            cursor = data.index(chunkEnd, offsetBy: 2)
        }
        return output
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
        let current = fd
        lock.unlock()
        if current >= 0 {
            _ = Darwin.shutdown(current, SHUT_RDWR)
        }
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
