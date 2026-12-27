import AppKit
import Darwin
import Foundation
import os
import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SSHMonApp

enum NetdNoticeTestFixtures {
    static func upgradeRequired(_ target: AirTTYUpgrade.Target) -> AirTTYConnError {
        AirTTYConnError(
            code: .upgradeRequired, message: "connection.upgrade.\(target.rawValue)", stage: .channel,
            upgrade: AirTTYUpgrade(target: target, requiredVersion: "2.0", missingCapabilities: target == .localNetd ? ["pty.outputSize"] : [])
        )
    }

    /// Creates a real Unix domain socket at `path` so `AirTTYControlSocketIdentity`
    /// observes an authentic kernel `(device, inode, birthTime)` identity.
    static func bindUnixSocket(at path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = Darwin.unlink(path)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd); throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dest in
                for i in 0..<bytes.count { dest[i] = bytes[i] }
            }
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno; Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    #if !SSHMON_MAS
    static let controlHelloInstanceID = "mesh-fixture"
    static let validControlHelloBody = Data(
        #"{"protocol":{"protocolVersion":"2.0","minProtocolVersion":"2.0","clientKind":"netd","clientVersion":"test","capabilities":["pty.hosted","pty.sessions","pty.shellGeneration","pty.inputDropped","pty.replayFrom","events.ptySession","pty.replayUntil","pty.outputGeneration","pty.outputSize","pty.resumeIntent","pty.closeRequest","conn.credentialSplit","conn.credentialProvider"]},"instanceId":"mesh-fixture"}"#.utf8
    )

    static func httpReply(status: String, headers: [String: String] = [:], body: Data) -> Data {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        var raw = Data((head + "\r\n").utf8)
        raw.append(body)
        return raw
    }

    /// Serves one full HTTP/1.1 request (headers + Content-Length body) over a socketpair,
    /// passing parsed `(method, path)` to `handler` to produce the wire response.
    static func makeOneShotHTTPPair(handler: @escaping @Sendable (String, String) -> Data) throws -> Int32 {
        var fds: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var yes: Int32 = 1
        _ = setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fds[1], SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        let (clientFD, serverFD) = (fds[0], fds[1])
        DispatchQueue.global(qos: .userInitiated).async {
            defer { _ = Darwin.close(serverFD) }
            var raw = Data(), buf = [UInt8](repeating: 0, count: 4096), expectedTotal: Int?
            let sep = Data("\r\n\r\n".utf8)
            while true {
                let n = buf.withUnsafeMutableBytes { Darwin.recv(serverFD, $0.baseAddress!, $0.count, 0) }
                if n <= 0 { break }
                raw.append(contentsOf: buf[0..<n])
                if expectedTotal == nil, let range = raw.range(of: sep) {
                    let cl = String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                        .first { $0.lowercased().hasPrefix("content-length:") }
                        .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                    expectedTotal = range.upperBound + cl
                }
                if let expectedTotal, raw.count >= expectedTotal { break }
            }
            guard let range = raw.range(of: sep) else { return }
            let parts = (String(decoding: raw[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").first ?? "").split(separator: " ")
            guard parts.count >= 2 else { return }
            let bytes = Array(handler(String(parts[0]), String(parts[1])))
            bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                while offset < bytes.count {
                    let written = Darwin.send(serverFD, base.advanced(by: offset), bytes.count - offset, 0)
                    if written <= 0 { break }
                    offset += written
                }
            }
        }
        return clientFD
    }
    #endif
}

/// Deterministic request barrier for coalescing, cancellation, and epoch-retry tests.
/// Any unexpected request beyond `maxExpectedRequests` fails immediately instead of hanging.
final class NetdStatusRequestGate: @unchecked Sendable {
    enum GateError: Error {
        case unexpectedExtraRequest(Int)
    }

    struct Request: Sendable {
        let reply: AsyncStream<Result<MeshDaemonStatus, any Error>>.Continuation

        func respond(_ result: Result<MeshDaemonStatus, any Error>) {
            reply.yield(result)
            reply.finish()
        }
    }

    private let maxExpectedRequests: Int
    private let stream: AsyncStream<Request>
    private let continuation: AsyncStream<Request>.Continuation
    private let count = OSAllocatedUnfairLock(initialState: 0)

    init(maxExpectedRequests: Int = 1) {
        self.maxExpectedRequests = maxExpectedRequests
        (stream, continuation) = AsyncStream.makeStream()
    }

    var requestCount: Int { count.withLock { $0 } }

    func nextStatus() async throws -> MeshDaemonStatus {
        let current = count.withLock { c -> Int in
            c += 1
            return c
        }
        guard current <= maxExpectedRequests else {
            throw GateError.unexpectedExtraRequest(current)
        }
        let (replies, reply) = AsyncStream<Result<MeshDaemonStatus, any Error>>.makeStream()
        defer { reply.finish() }
        continuation.yield(Request(reply: reply))
        for await response in replies {
            return try response.get()
        }
        throw CancellationError()
    }

    func nextRequest(_ label: String) async throws -> Request {
        try await nextAirTTYTestEvent(stream, label, timeout: airTTYRealProcessTestHangLimit)
    }
}

/// Controllable IPC double supporting cached `upgradeRequired(.localNetd)`
/// semantics matching `AirTTYControlNegotiator`, plus deterministic
/// `refreshPeers` event signaling without non-observable polling.
final class ControlledAuthIPCClient: MeshIPCClientProtocol, MeshIPCPeerVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private var statusResult: Result<MeshDaemonStatus, any Error> = .success(MeshDaemonStatus(running: true))
    private var readinessInstanceID = "controlled-instance-1"
    private var cachedUpgradeError: AirTTYConnError?
    private var renegotiationResult: Result<Void, any Error> = .success(())
    private var loginResult: Result<MeshDaemonStatus, any Error> = .success(MeshDaemonStatus(running: true, loggedIn: true))
    private var logoutResult: Result<MeshDaemonStatus, any Error> = .success(MeshDaemonStatus(running: true, loggedIn: false))
    private var restartHandler: (@Sendable ([String]) throws -> Void)?
    private var peerPIDProvider: (@Sendable () -> Int32?)?
    private var peerVerifiedRestartCalls: [[String]] = []
    private var peerRejectedRestartCalls = 0
    private var loginCallCount = 0
    private var renegotiateCallCount = 0
    private var refreshPeersCallCount = 0
    private var refreshPeersWaiters: [UUID: AsyncStream<Int>.Continuation] = [:]
    private let statusOverride: (@Sendable () async throws -> MeshDaemonStatus)?
    private let readinessOverride: (@Sendable (TimeInterval) async throws -> MeshDaemonReadiness)?

    init(
        statusOverride: (@Sendable () async throws -> MeshDaemonStatus)? = nil,
        readinessOverride: (@Sendable (TimeInterval) async throws -> MeshDaemonReadiness)? = nil
    ) {
        self.statusOverride = statusOverride
        self.readinessOverride = readinessOverride
    }

    deinit {
        let waiters = lock.withLock { () -> [AsyncStream<Int>.Continuation] in
            let current = Array(refreshPeersWaiters.values)
            refreshPeersWaiters.removeAll()
            return current
        }
        for waiter in waiters { waiter.finish() }
    }

    var loginCalls: Int { lock.withLock { loginCallCount } }
    var renegotiateCalls: Int { lock.withLock { renegotiateCallCount } }
    var refreshPeersCalls: Int { lock.withLock { refreshPeersCallCount } }
    var peerVerifiedRestarts: [[String]] { lock.withLock { peerVerifiedRestartCalls } }
    var peerRejectedRestarts: Int { lock.withLock { peerRejectedRestartCalls } }

    func refreshPeersEvents() -> AsyncStream<Int> {
        let (events, waiter) = AsyncStream<Int>.makeStream()
        let id = UUID()
        let current = lock.withLock { () -> Int in
            refreshPeersWaiters[id] = waiter
            return refreshPeersCallCount
        }
        waiter.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.refreshPeersWaiters.removeValue(forKey: id) }
        }
        if current > 0 { waiter.yield(current) }
        return events
    }

    func setStatusResult(_ result: Result<MeshDaemonStatus, any Error>) { lock.withLock { statusResult = result } }
    func setInstanceID(_ id: String) { lock.withLock { readinessInstanceID = id } }
    func setCachedUpgradeError(_ error: AirTTYConnError?) { lock.withLock { cachedUpgradeError = error } }
    func setRenegotiationResult(_ result: Result<Void, any Error>) { lock.withLock { renegotiationResult = result } }
    func setLoginResult(_ result: Result<MeshDaemonStatus, any Error>) { lock.withLock { loginResult = result } }
    func setLogoutResult(_ result: Result<MeshDaemonStatus, any Error>) { lock.withLock { logoutResult = result } }
    func setRestartHandler(_ handler: (@Sendable ([String]) throws -> Void)?) { lock.withLock { restartHandler = handler } }
    func setPeerPIDProvider(_ provider: (@Sendable () -> Int32?)?) { lock.withLock { peerPIDProvider = provider } }

    func readiness(timeout: TimeInterval) async throws -> MeshDaemonReadiness {
        if let readinessOverride { return try await readinessOverride(timeout) }
        let current = try await status(timeout: timeout)
        let id = lock.withLock { readinessInstanceID }
        return MeshDaemonReadiness(status: current, instanceID: id)
    }

    func status(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        if let statusOverride { return try await statusOverride() }
        return try lock.withLock {
            if let cachedUpgradeError { throw cachedUpgradeError }
            return try statusResult.get()
        }
    }

    func verifyIncompatiblePeer(pid: Int32, timeout: TimeInterval) async throws -> Bool {
        let (provider, result) = lock.withLock { (peerPIDProvider, renegotiationResult) }
        if let provider, provider() != pid { throw MeshIPCFailure.peerRejected }
        if case .failure(let error as AirTTYConnError) = result {
            return error.code == .upgradeRequired && error.upgrade?.target == .localNetd
        }
        try result.get()
        return false
    }

    func renegotiateControl(timeout: TimeInterval) async throws {
        try lock.withLock {
            renegotiateCallCount += 1
            try renegotiationResult.get()
            cachedUpgradeError = nil
        }
    }

    func login(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try await loginWithTOTP(serverURL: serverURL, username: username, password: password, totpCode: nil, deviceName: deviceName, timeout: timeout)
    }

    func loginWithTOTP(serverURL: String, username: String, password: String, totpCode: String?, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try lock.withLock {
            loginCallCount += 1
            return try loginResult.get()
        }
    }

    func register(serverURL: String, username: String, password: String, deviceName: String, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try lock.withLock {
            loginCallCount += 1
            return try loginResult.get()
        }
    }

    func logout(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        try lock.withLock { try logoutResult.get() }
    }

    func shutdown(timeout: TimeInterval) async throws {}

    func restart(confirmedSessions: [String], timeout: TimeInterval) async throws {
        let handler = lock.withLock { restartHandler }
        if let handler { try handler(confirmedSessions) }
    }

    func restart(
        confirmedSessions: [String],
        verifyingPeer: @escaping @Sendable (Int32) -> Bool,
        timeout: TimeInterval
    ) async throws {
        let (provider, statusPID, handler) = lock.withLock {
            () -> ((@Sendable () -> Int32?)?, Int32?, (@Sendable ([String]) throws -> Void)?) in
            let fallbackPID: Int32? = if case .success(let st) = statusResult, st.pid > 0 { Int32(st.pid) } else { nil }
            return (peerPIDProvider, fallbackPID, restartHandler)
        }
        if let provider {
            guard let pid = provider(), verifyingPeer(pid) else {
                lock.withLock { peerRejectedRestartCalls += 1 }
                throw MeshIPCError.peerUIDMismatch
            }
        } else if let statusPID, !verifyingPeer(statusPID) {
            lock.withLock { peerRejectedRestartCalls += 1 }
            throw MeshIPCError.peerUIDMismatch
        }
        lock.withLock { peerVerifiedRestartCalls.append(confirmedSessions) }
        if let handler { try handler(confirmedSessions) }
    }

    func updateSelfPolicy(_ policy: MeshNodeSelfPolicy, timeout: TimeInterval) async throws -> MeshDaemonStatus {
        MeshDaemonStatus(running: true)
    }

    func createShare(_ createRequest: MeshCreateShareRequest, timeout: TimeInterval) async throws -> MeshShareCodeInfo {
        MeshShareCodeInfo(id: "s", code: "AT-0000-0000", shareUrl: "airtty://share/AT-0000-0000", nodeId: createRequest.nodeId)
    }

    func revokeShare(shareID: String, timeout: TimeInterval) async throws {}
    func revokeGrant(grantID: String, timeout: TimeInterval) async throws {}

    func redeemShare(serverURL: String, code: String, timeout: TimeInterval) async throws -> MeshShareGrantInfo {
        MeshShareGrantInfo(id: "g", code: code, nodeId: "node-g")
    }

    func pingPeer(nodeID: String, timeout: TimeInterval) async throws -> MeshPeerRuntimeStatus {
        MeshPeerRuntimeStatus(node: MeshNodeInfo(id: nodeID, name: "Peer", online: true), route: AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 5, peerService: .peer, observedAt: .now))
    }

    func refreshPeers(timeout: TimeInterval) async throws -> MeshDaemonStatus {
        let (count, waiters, result) = lock.withLock {
            () -> (Int, [AsyncStream<Int>.Continuation], Result<MeshDaemonStatus, any Error>) in
            refreshPeersCallCount += 1
            return (refreshPeersCallCount, Array(refreshPeersWaiters.values), statusResult)
        }
        for waiter in waiters { waiter.yield(count) }
        return try result.get()
    }

    func reportSnapshots(_ request: MeshSnapshotReportRequest, timeout: TimeInterval) async throws -> MeshSnapshotReportResponse {
        MeshSnapshotReportResponse(ok: true, nextIntervalSeconds: 15)
    }

    func createWatchToken(timeout: TimeInterval) async throws -> MeshWatchTokenResponse {
        MeshWatchTokenResponse(token: "smw_0000", createdAt: "2026-12-26T00:00:00Z")
    }
}

#if !SSHMON_MAS
/// Scripted LaunchAgent double exercising approval revocation and task
/// cancellation across missing-job registration / kickstart transitions
/// (with zero unregister capability).
final class ScriptedExit113TransitionService: DaemonLaunchAgentServicing, @unchecked Sendable {
    enum Mode: Sendable {
        case revokeOnRegisterFailure
        case revokeOnRegisterSuccess
        case holdKickstartForCancel
    }

    let plistName = DaemonLaunchAgentController.defaultPlistName
    let isPlistBundled = true
    private let mode: Mode
    private let state = OSAllocatedUnfairLock(
        initialState: (
            status: DaemonLaunchAgentStatus.enabled,
            jobState: DaemonLaunchAgentJobState.missing,
            events: [AirTTYMockLaunchAgentService.RecordedEvent]()
        )
    )
    private let kickstartEntered: AsyncStream<Void>
    private let kickstartEnteredCont: AsyncStream<Void>.Continuation
    private let kickstartRelease: AsyncStream<any Error>
    private let kickstartReleaseCont: AsyncStream<any Error>.Continuation

    init(mode: Mode) {
        self.mode = mode
        (kickstartEntered, kickstartEnteredCont) = AsyncStream.makeStream()
        (kickstartRelease, kickstartReleaseCont) = AsyncStream.makeStream()
    }

    var events: [AirTTYMockLaunchAgentService.RecordedEvent] { state.withLock { $0.events } }
    func currentStatus() -> DaemonLaunchAgentStatus { state.withLock { $0.status } }
    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        state.withLock { pid == expected.pid && $0.jobState == .running(expected) }
    }
    func currentJobState() async -> DaemonLaunchAgentJobState { state.withLock { $0.jobState } }
    func openLoginItemsSettings() {}

    func waitForKickstartEntry() async throws {
        try await nextAirTTYTestEvent(kickstartEntered, "kickstart entered", timeout: airTTYRealProcessTestHangLimit)
    }

    func releaseKickstart(with error: any Error) {
        kickstartReleaseCont.yield(error)
        kickstartReleaseCont.finish()
    }

    func register() throws {
        state.withLock { $0.events.append(.register) }
        switch mode {
        case .revokeOnRegisterFailure:
            state.withLock { $0.status = .requiresApproval }
            throw NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "approval revoked"])
        case .revokeOnRegisterSuccess:
            state.withLock { $0.status = .requiresApproval }
        case .holdKickstartForCancel:
            state.withLock { $0.jobState = .stopped }
        }
    }

    func kickstart(restarting: Bool) async throws {
        state.withLock { $0.events.append(.kickstart(restarting: restarting)) }
        switch mode {
        case .revokeOnRegisterFailure, .revokeOnRegisterSuccess:
            throw AirTTYLaunchAgentStartError.exitCode(113)
        case .holdKickstartForCancel:
            kickstartEnteredCont.yield(())
            kickstartEnteredCont.finish()
            var iterator = kickstartRelease.makeAsyncIterator()
            if let error = await iterator.next() { throw error }
            try Task.checkCancellation()
            throw AirTTYLaunchAgentStartError.exitCode(113)
        }
    }
}
#endif
