#if DEBUG
import CryptoKit
import Foundation

// MARK: - Fake Stream Handles

public final class FakeExecHandle: ExecHandle, @unchecked Sendable {
    public let sessionID: String
    public let stdout: AsyncStream<Data>
    public let stderr: AsyncStream<Data>

    private let stdoutContinuation: AsyncStream<Data>.Continuation
    private let stderrContinuation: AsyncStream<Data>.Continuation
    private let exit: Result<Int32, any Error>
    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _isClosed = false
    private var exitErrors: [any Error] = []

    public var route: AirTTYRoute { lock.airttySync { _route } }
    public var isClosed: Bool { lock.airttySync { _isClosed } }

    public init(
        sessionID: String,
        route: AirTTYRoute,
        stdoutChunks: [Data] = [],
        stderrChunks: [Data] = [],
        exit: Result<Int32, any Error> = .success(0)
    ) {
        self.sessionID = sessionID; self._route = route; self.exit = exit
        let out = AsyncStream.makeStream(of: Data.self); let err = AsyncStream.makeStream(of: Data.self)
        self.stdout = out.stream; self.stdoutContinuation = out.continuation
        self.stderr = err.stream; self.stderrContinuation = err.continuation
        for chunk in stdoutChunks { out.continuation.yield(chunk) }; out.continuation.finish()
        for chunk in stderrChunks { err.continuation.yield(chunk) }; err.continuation.finish()
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func scriptExitError(_ error: any Error) { lock.airttySync { exitErrors.append(error) } }
    public func waitExit() async throws -> Int32 {
        try lock.airttySync {
            if let error = airttyPopFirst(&exitErrors) { throw error }
            return try exit.get()
        }
    }
    public func close() async { lock.airttySync { _isClosed = true }; stdoutContinuation.finish(); stderrContinuation.finish() }
}

public final class FakeSFTPHandle: SFTPHandle, @unchecked Sendable {
    public let sessionID: String

    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _writtenData: [Data] = []
    private var _isClosed = false
    private var readBuffer: Data
    private var readErrors: [any Error] = []
    private var writeErrors: [any Error] = []

    public var route: AirTTYRoute { lock.airttySync { _route } }
    public var writtenData: [Data] { lock.airttySync { _writtenData } }
    public var isClosed: Bool { lock.airttySync { _isClosed } }

    public init(sessionID: String, route: AirTTYRoute, initialReads: [Data] = []) {
        self.sessionID = sessionID; self._route = route
        self.readBuffer = initialReads.reduce(into: Data()) { $0.append($1) }
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func enqueueRead(_ data: Data) { lock.airttySync { readBuffer.append(data) } }
    public func scriptReadError(_ error: any Error) { lock.airttySync { readErrors.append(error) } }
    public func scriptWriteError(_ error: any Error) { lock.airttySync { writeErrors.append(error) } }
    public func write(_ data: Data) async throws {
        try lock.airttySync { _writtenData.append(data); if let e = airttyPopFirst(&writeErrors) { throw e } }
    }
    public func close() async { lock.airttySync { _isClosed = true } }
    public func read(maxBytes: Int) async throws -> Data {
        try lock.airttySync {
            if let error = airttyPopFirst(&readErrors) { throw error }
            let limit = max(0, maxBytes)
            guard !_isClosed, limit > 0, !readBuffer.isEmpty else { return Data() }
            let end = readBuffer.index(readBuffer.startIndex, offsetBy: min(limit, readBuffer.count))
            let chunk = Data(readBuffer[readBuffer.startIndex..<end])
            readBuffer.removeSubrange(readBuffer.startIndex..<end)
            return chunk
        }
    }
}

public final class FakeMonitorHandle: MonitorHandle, @unchecked Sendable {
    public let sessionID: String
    public let lines: AsyncThrowingStream<String, any Error>

    private let continuation: AsyncThrowingStream<String, any Error>.Continuation
    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _detailActiveHistory: [Bool] = []
    private var _isClosed = false
    private var detailErrors: [any Error] = []

    public var route: AirTTYRoute { lock.airttySync { _route } }
    public var detailActiveHistory: [Bool] { lock.airttySync { _detailActiveHistory } }
    public var isClosed: Bool { lock.airttySync { _isClosed } }

    public init(sessionID: String, route: AirTTYRoute, initialLines: [String] = [], finishAfterInitial: Bool = false) {
        self.sessionID = sessionID; self._route = route
        let (stream, cont) = AsyncThrowingStream.makeStream(of: String.self)
        self.lines = stream; self.continuation = cont
        for line in initialLines { cont.yield(line) }
        if finishAfterInitial { cont.finish() }
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func emitLine(_ line: String) { continuation.yield(line) }
    public func finishLines(throwing error: (any Error)? = nil) { continuation.finish(throwing: error) }
    public func scriptDetailError(_ error: any Error) { lock.airttySync { detailErrors.append(error) } }
    public func setDetailActive(_ active: Bool) async throws {
        try lock.airttySync { _detailActiveHistory.append(active); if let e = airttyPopFirst(&detailErrors) { throw e } }
    }
    public func close() async { lock.airttySync { _isClosed = true }; continuation.finish() }
}

// MARK: - Fake Trust, Preferences & Maintenance Sub-Services

public final class FakeTrustService: TrustService, @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var entries: [AirTTYTrustEntry]
    private var errors: [any Error] = []
    private var resetRequests: [AirTTYTarget] = []

    public var resetTargets: [AirTTYTarget] { lock.airttySync { resetRequests } }

    public init(entries: [AirTTYTrustEntry] = [], now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_765_171_200) }) {
        self.entries = entries; self.now = now
    }

    public func enqueueError(_ error: any Error) { lock.airttySync { errors.append(error) } }
    public func list() async throws -> [AirTTYTrustEntry] {
        try lock.airttySync { if let e = airttyPopFirst(&errors) { throw e }; return entries }
    }

    public func accept(host: String, port: Int, publicKey: String, replace: Bool) async throws {
        try lock.airttySync {
            if let error = airttyPopFirst(&errors) { throw error }
            let appIndex = entries.firstIndex { $0.host == host && $0.port == port && $0.source == .app }
            let hasConflict: Bool
            if let appIndex {
                hasConflict = entries[appIndex].publicKey != publicKey
            } else {
                let matching = entries.filter { $0.host == host && $0.port == port }
                hasConflict = !matching.isEmpty && !matching.contains { $0.publicKey == publicKey }
            }
            if hasConflict && !replace {
                throw AirTTYConnError(
                    code: .hostKeyChanged,
                    message: "Host key already exists; pass replace=true after confirmation.",
                    retryable: false,
                    stage: .hostIdentity
                )
            }
            let algorithm = publicKey.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "ssh-ed25519"
            let name = host.hasPrefix("airtty-scope-") || port == 22 ? host : "[\(host)]:\(port)"
            let identity = ["app", name, algorithm, publicKey].joined(separator: "\0")
            let id = SHA256.hash(data: Data(identity.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            let entry = AirTTYTrustEntry(
                id: id, host: host, port: port, algorithm: algorithm,
                fingerprintSHA256: "SHA256:fake-\(host)-\(port)",
                publicKey: publicKey, source: .app, addedAt: now()
            )
            if let appIndex { entries[appIndex] = entry } else { entries.append(entry) }
        }
    }

    public func reset(target: AirTTYTarget) async throws {
        try lock.airttySync {
            resetRequests.append(target)
            if let error = airttyPopFirst(&errors) { throw error }
            let host = target.host
            let port = target.port == 0 ? 22 : target.port
            let matching = entries.filter { $0.host == host && $0.port == port }
            if matching.contains(where: \.hashed) || (!matching.isEmpty && matching.allSatisfy({ $0.source == .user })) {
                throw AirTTYConnError(
                    code: .trustReadOnly,
                    message: "Cannot reset read-only or hashed known_hosts entry.",
                    retryable: false,
                    stage: .hostIdentity
                )
            }
            entries.removeAll { $0.host == host && $0.port == port && $0.source == .app && !$0.hashed }
        }
    }

    public func remove(id: String) async throws {
        try lock.airttySync {
            if let error = airttyPopFirst(&errors) { throw error }
            guard let entry = entries.first(where: { $0.id == id }) else {
                throw AirTTYConnError(code: .invalidRequest, message: "条目不存在", retryable: false)
            }
            guard entry.source == .app, !entry.hashed else {
                throw AirTTYConnError(
                    code: .trustReadOnly, message: "Cannot delete a read-only known_hosts entry.",
                    retryable: false, stage: .hostIdentity
                )
            }
            entries.removeAll { $0.id == id }
        }
    }
}

public final class FakeConnectionPreferencesService: ConnectionPreferencesService, @unchecked Sendable {
    private let lock = NSLock()
    private var current: AirTTYConnectionPreferences
    private var _updatedHistory: [AirTTYConnectionPreferences] = []
    private var errors: [any Error] = []

    public var updatedHistory: [AirTTYConnectionPreferences] { lock.airttySync { _updatedHistory } }
    public init(initial: AirTTYConnectionPreferences = AirTTYConnectionPreferences()) { self.current = initial }
    public func setBypassTUNSupported(_ supported: Bool) { lock.airttySync { current.bypassTUNSupported = supported } }
    public func enqueueError(_ error: any Error) { lock.airttySync { errors.append(error) } }
    public func get() async throws -> AirTTYConnectionPreferences {
        try lock.airttySync { if let e = airttyPopFirst(&errors) { throw e }; return current }
    }
    public func update(_ preferences: AirTTYConnectionPreferences) async throws {
        try lock.airttySync {
            if let error = airttyPopFirst(&errors) { throw error }
            _updatedHistory.append(preferences)
            current.bypassTUN = preferences.bypassTUN
            current.perHost = preferences.perHost
        }
    }
}

public final class FakeConnectionMaintenanceService: ConnectionMaintenanceService, @unchecked Sendable {
    public enum Operation: Hashable, Sendable { case engineOptions, test, generateKey, deployKey, cwd, agents }

    public struct TestCall: Equatable, Sendable {
        public let target: AirTTYTarget
        public let sessionID: String?
        public let timeoutSeconds: Int?
        public let interactive: Bool
        public init(target: AirTTYTarget, sessionID: String? = nil, timeoutSeconds: Int? = nil, interactive: Bool = true) {
            self.target = target; self.sessionID = sessionID; self.timeoutSeconds = timeoutSeconds; self.interactive = interactive
        }
    }

    public struct KeygenCall: Equatable, Sendable {
        public let comment: String
        public let savePath: String?
        public let overwrite: Bool
        public init(comment: String, savePath: String? = nil, overwrite: Bool = false) {
            self.comment = comment; self.savePath = savePath; self.overwrite = overwrite
        }
    }

    public struct DeployKeyCall: Equatable, Sendable {
        public let target: AirTTYTarget
        public let publicKey: String
        public let sessionID: String?
        public let interactive: Bool
        public init(target: AirTTYTarget, publicKey: String, sessionID: String? = nil, interactive: Bool = true) {
            self.target = target; self.publicKey = publicKey; self.sessionID = sessionID; self.interactive = interactive
        }
    }

    private struct State {
        var engineOptionsCalls: [AirTTYTarget] = []
        var testCalls: [TestCall] = []
        var keygenCalls: [KeygenCall] = []
        var deployKeyCalls: [DeployKeyCall] = []
        var cwdSessionIDs: [String] = []
        var agentsCallCount = 0
        var engineOptionsResults: [Result<AirTTYEngineOptions, any Error>] = []
        var testResults: [Result<AirTTYProbeReport, any Error>] = []
        var keygenResults: [Result<AirTTYGeneratedKeyPair, any Error>] = []
        var deployKeyResults: [Result<AirTTYDeployKeyResult, any Error>] = []
        var cwdResults: [Result<String, any Error>] = []
        var agentsResults: [Result<[AirTTYAgentSocketCandidate], any Error>] = []
        var errors: [Operation: [any Error]] = [:]

        mutating func popError(for operation: Operation) -> (any Error)? {
            guard var queue = errors[operation], !queue.isEmpty else { return nil }
            let error = queue.removeFirst()
            errors[operation] = queue.isEmpty ? nil : queue
            return error
        }
    }

    private let lock = NSLock()
    private var state = State()
    private let cwdAction: @Sendable (String) async throws -> String

    public init(cwdAction: @escaping @Sendable (String) async throws -> String = { _ in "/home/fake" }) {
        self.cwdAction = cwdAction
    }

    public var engineOptionsCalls: [AirTTYTarget] { lock.airttySync { state.engineOptionsCalls } }
    public var testCalls: [TestCall] { lock.airttySync { state.testCalls } }
    public var keygenCalls: [KeygenCall] { lock.airttySync { state.keygenCalls } }
    public var deployKeyCalls: [DeployKeyCall] { lock.airttySync { state.deployKeyCalls } }
    public var cwdSessionIDs: [String] { lock.airttySync { state.cwdSessionIDs } }
    public var agentsCallCount: Int { lock.airttySync { state.agentsCallCount } }

    public func scriptEngineOptionsResults(_ results: [Result<AirTTYEngineOptions, any Error>]) {
        lock.airttySync { state.engineOptionsResults.append(contentsOf: results) }
    }
    public func scriptTestResults(_ results: [Result<AirTTYProbeReport, any Error>]) { lock.airttySync { state.testResults.append(contentsOf: results) } }
    public func scriptKeygenResults(_ results: [Result<AirTTYGeneratedKeyPair, any Error>]) { lock.airttySync { state.keygenResults.append(contentsOf: results) } }
    public func scriptDeployKeyResults(_ results: [Result<AirTTYDeployKeyResult, any Error>]) { lock.airttySync { state.deployKeyResults.append(contentsOf: results) } }
    public func scriptCWDResults(_ results: [Result<String, any Error>]) { lock.airttySync { state.cwdResults.append(contentsOf: results) } }
    public func scriptAgentsResults(_ results: [Result<[AirTTYAgentSocketCandidate], any Error>]) { lock.airttySync { state.agentsResults.append(contentsOf: results) } }
    public func enqueueError(_ error: any Error, for operation: Operation) { lock.airttySync { state.errors[operation, default: []].append(error) } }
    public func reset() { lock.airttySync { state = State() } }

    public func engineOptions(target: AirTTYTarget) async throws -> AirTTYEngineOptions {
        try lock.airttySync {
            state.engineOptionsCalls.append(target)
            if let error = state.popError(for: .engineOptions) { throw error }
            if let scripted = airttyPopFirst(&state.engineOptionsResults) { return try scripted.get() }
            if target.peerService == .peer {
                guard target.engine == .auto else {
                    throw AirTTYConnError(
                        code: .invalidRequest, message: "Native Mesh peers require automatic engine selection",
                        stage: .route, engineReasons: [.meshPeer]
                    )
                }
                let unavailable = AirTTYEngineOptions.Availability(available: false, reasons: [.meshPeer])
                return AirTTYEngineOptions(
                    auto: .init(engine: .netd, reasons: [.meshPeer]), sshcore: unavailable, openssh: unavailable
                )
            }
            if target.local && target.engine != .auto {
                throw AirTTYConnError(
                    code: .invalidRequest, message: "Local targets require automatic engine selection", stage: .route
                )
            }
            let availability = AirTTYEngineOptions.Availability(available: !target.local)
            return AirTTYEngineOptions(
                auto: .init(engine: target.local ? nil : .sshcore), sshcore: availability, openssh: availability
            )
        }
    }

    public func test(_ target: AirTTYTarget, sessionID: String?, timeoutSeconds: Int?, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> AirTTYProbeReport {
        try lock.airttySync {
            state.testCalls.append(TestCall(target: target, sessionID: sessionID, timeoutSeconds: timeoutSeconds, interactive: interactive))
            if let error = state.popError(for: .test) { throw error }
            if let scripted = airttyPopFirst(&state.testResults) { return try scripted.get() }
            if target.peerService == .peer {
                let route = AirTTYRoute(
                    kind: .meshDirect, engine: .netd, via: target.peerNodeID.map { [$0] },
                    rttMs: 3, peerService: .peer, observedAt: Date(timeIntervalSince1970: 1_765_171_200)
                )
                return AirTTYProbeReport(
                    ok: true, tcpConnectMs: 0, jumpConnectMs: 0, sshHandshakeMs: 0, totalMs: 3,
                    serverVersion: "", hostKeyAlgorithm: "", hostKeyFingerprint: "",
                    availableAuthMethods: [], authenticated: false,
                    remoteSystemSummary: "", failedStage: "", error: "",
                    stages: [.init(name: "route", label: "Mesh", status: "ok", durationMs: 3, detail: "reachable")],
                    engine: .netd, engineReasons: [.meshPeer], route: route
                )
            }
            return AirTTYProbeReport(
                ok: true, tcpConnectMs: 5, jumpConnectMs: 0, sshHandshakeMs: 12, totalMs: 17,
                serverVersion: "SSH-2.0-FakeAirTTY", hostKeyAlgorithm: "ssh-ed25519",
                hostKeyFingerprint: "SHA256:fake-\(target.host)-\(target.port)",
                availableAuthMethods: ["publickey"], authenticated: true,
                remoteSystemSummary: "Linux fake 6.1", failedStage: "", error: "",
                stages: [
                    AirTTYProbeStage(name: "tcp", label: "TCP", status: "ok", durationMs: 5, detail: "connected"),
                    AirTTYProbeStage(name: "handshake", label: "SSH", status: "ok", durationMs: 12, detail: "authenticated"),
                ],
                engine: target.engine == .openssh ? .openssh : .sshcore
            )
        }
    }

    public func generateKey(comment: String, savePath: String?, overwrite: Bool) async throws -> AirTTYGeneratedKeyPair {
        try lock.airttySync {
            state.keygenCalls.append(KeygenCall(comment: comment, savePath: savePath, overwrite: overwrite))
            if let error = state.popError(for: .generateKey) { throw error }
            if let scripted = airttyPopFirst(&state.keygenResults) { return try scripted.get() }
            let basePath = savePath ?? "/tmp/fake_id_ed25519"
            let suffix = comment.isEmpty ? "" : " \(comment)"
            return AirTTYGeneratedKeyPair(
                publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeAirTTYTestKeyMaterial00000000000000\(suffix)",
                privateKeyPEM: "-----BEGIN OPENSSH PRIVATE KEY-----\nFAKE-TEST-KEY\n-----END OPENSSH PRIVATE KEY-----\n",
                privateKeyPath: basePath, publicKeyPath: "\(basePath).pub",
                fingerprint: "SHA256:fake-generated-key", comment: comment
            )
        }
    }

    public func deployKey(_ target: AirTTYTarget, publicKey: String, sessionID: String?, interactive: Bool, requestContext: AirTTYConnectionRequestContext) async throws -> AirTTYDeployKeyResult {
        try lock.airttySync {
            state.deployKeyCalls.append(DeployKeyCall(target: target, publicKey: publicKey, sessionID: sessionID, interactive: interactive))
            if let error = state.popError(for: .deployKey) { throw error }
            if let scripted = airttyPopFirst(&state.deployKeyResults) { return try scripted.get() }
            guard target.peerService != .peer else {
                throw AirTTYConnError(
                    code: .invalidRequest, message: "Native Mesh peers do not use SSH public keys",
                    stage: .route, engineReasons: [.meshPeer]
                )
            }
            return AirTTYDeployKeyResult(ok: true, alreadyInstalled: false, fingerprint: "SHA256:fake-deployed-key", message: "deployed")
        }
    }

    public func cwd(sessionID: String) async throws -> String {
        let scripted = try lock.airttySync {
            state.cwdSessionIDs.append(sessionID)
            if let error = state.popError(for: .cwd) { throw error }
            return try airttyPopFirst(&state.cwdResults)?.get()
        }
        if let scripted { return scripted }
        return try await cwdAction(sessionID)
    }

    public func agents() async throws -> [AirTTYAgentSocketCandidate] {
        try lock.airttySync {
            state.agentsCallCount += 1
            if let error = state.popError(for: .agents) { throw error }
            if let scripted = airttyPopFirst(&state.agentsResults) { return try scripted.get() }
            return []
        }
    }
}
#endif
