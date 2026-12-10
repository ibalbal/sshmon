#if DEBUG
import Foundation

// MARK: - Fake Stream Handles

public final class FakePTYHandle: PTYHandle, @unchecked Sendable {
    private static let inputLimit = 64 * 1024

    public let sessionID: String
    public let ptySessionID: String?
    public let clientInstanceID = UUID().uuidString
    public let resumed: Bool
    public let output: AsyncStream<Data>
    public let inputEvents: AsyncStream<AirTTYPTYInputEvent>

    private let continuation: AsyncStream<Data>.Continuation
    private let inputContinuation: AsyncStream<AirTTYPTYInputEvent>.Continuation
    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _writtenData: [Data] = []
    private var _resizedSizes: [TerminalSize] = []
    private var pendingInput = Data()
    private var isQueueingInput = false
    private var writeAction: (@Sendable (Data) async -> Void)?
    private var _isDetached = false
    private var _detachCount = 0
    private var _isClosed = false
    private var _wasTransportInterrupted = false
    private var emittedOffset: UInt64
    private var scriptedDetachOffset: UInt64?
    private var _exitCode: Int32?
    private var exitErrors: [any Error] = []
    private var writeErrors: [any Error] = []
    private var resizeErrors: [any Error] = []

    public var route: AirTTYRoute { lock.airttySync { _route } }
    public var writtenData: [Data] { lock.airttySync { _writtenData } }
    public var resizedSizes: [TerminalSize] { lock.airttySync { _resizedSizes } }
    public var queuedInputBytes: Int { lock.airttySync { pendingInput.count } }
    public var wasTransportInterrupted: Bool { lock.airttySync { _wasTransportInterrupted } }
    public var isDetached: Bool { lock.airttySync { _isDetached } }
    public var detachCount: Int { lock.airttySync { _detachCount } }
    public var isClosed: Bool { lock.airttySync { _isClosed } }

    public init(
        sessionID: String,
        ptySessionID: String? = nil,
        resumed: Bool = false,
        route: AirTTYRoute,
        initialOutputs: [Data] = [],
        detachOffset: UInt64 = 0,
        exitCode: Int32? = 0,
        finishAfterInitial: Bool = false
    ) {
        self.sessionID = sessionID; self.ptySessionID = ptySessionID; self.resumed = resumed
        self._route = route; self._exitCode = exitCode
        self.emittedOffset = detachOffset + initialOutputs.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        self.output = stream; self.continuation = cont
        (inputEvents, inputContinuation) = AsyncStream.makeStream(of: AirTTYPTYInputEvent.self)
        for chunk in initialOutputs { cont.yield(chunk) }
        if finishAfterInitial { cont.finish() }
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func emitOutput(_ data: Data) { lock.airttySync { emittedOffset += UInt64(data.count) }; continuation.yield(data) }
    public func emitOutput(_ text: String) { emitOutput(Data(text.utf8)) }
    public func finishOutput() {
        _ = relinquishInput(toSameSession: false)
        continuation.finish()
    }
    public func interruptTransport(_ error: AirTTYConnError) {
        lock.airttySync {
            _wasTransportInterrupted = true
            exitErrors.append(error)
            if ptySessionID == nil { discardInput() }
            if pendingInput.isEmpty { inputContinuation.finish() }
        }
        continuation.finish()
    }
    public func emitInputEvent(_ event: AirTTYPTYInputEvent) { inputContinuation.yield(event) }
    public func scriptDetachOffset(_ offset: UInt64) { lock.airttySync { scriptedDetachOffset = offset } }
    public func scriptExitCode(_ exitCode: Int32?) { lock.airttySync { _exitCode = exitCode } }
    public func scriptExitError(_ error: any Error) { lock.airttySync { exitErrors.append(error) } }
    public func scriptWriteError(_ error: any Error) { lock.airttySync { writeErrors.append(error) } }
    public func scriptResizeError(_ error: any Error) { lock.airttySync { resizeErrors.append(error) } }
    public func setWriteAction(_ action: @escaping @Sendable (Data) async -> Void) {
        lock.airttySync { writeAction = action }
    }

    public func write(_ data: Data) async throws {
        let action = try lock.airttySync { () -> (@Sendable (Data) async -> Void)? in
            if _wasTransportInterrupted { throw CancellationError() }
            if isQueueingInput && !_isDetached && !_isClosed {
                let available = Self.inputLimit - pendingInput.count
                pendingInput.append(data.prefix(available))
                if data.count > available {
                    inputContinuation.yield(.queueFull(rejectedBytes: data.count - available))
                }
                return nil
            }
            _writtenData.append(data)
            if let error = airttyPopFirst(&writeErrors) { throw error }
            return writeAction
        }
        await action?(data)
    }

    func applyPhase(_ phase: AirTTYSessionPhase) {
        lock.airttySync {
            guard !_isClosed, !_isDetached else { return }
            switch phase {
            case .connecting, .reconnecting:
                isQueueingInput = true
            case .connected:
                isQueueingInput = false
                discardInput()
            case .failed, .closed:
                break
            }
        }
    }

    func relinquishInput(toSameSession: Bool) -> Data {
        lock.airttySync {
            if !toSameSession { discardInput() }
            let input = pendingInput
            pendingInput = Data()
            inputContinuation.finish()
            return input
        }
    }

    private func discardInput() {
        guard !pendingInput.isEmpty else { return }
        inputContinuation.yield(.discarded(bytes: pendingInput.count))
        pendingInput.removeAll(keepingCapacity: true)
    }
    public func resize(_ size: TerminalSize) async throws {
        try lock.airttySync { _resizedSizes.append(size); if let e = airttyPopFirst(&resizeErrors) { throw e } }
    }
    public func detach() async -> UInt64 {
        let offset = lock.airttySync { () -> UInt64 in
            _isDetached = true; _detachCount += 1
            if ptySessionID == nil { discardInput() }
            if pendingInput.isEmpty { inputContinuation.finish() }
            return scriptedDetachOffset ?? emittedOffset
        }
        continuation.finish()
        return offset
    }
    public func waitExit() async throws -> Int32? {
        try lock.airttySync {
            if let error = airttyPopFirst(&exitErrors) { throw error }
            return _isDetached ? nil : _exitCode
        }
    }
    public func close() async {
        lock.airttySync { _isClosed = true }
        finishOutput()
    }
}

public final class FakeExecHandle: ExecHandle, @unchecked Sendable {
    public let sessionID: String
    public let stdout: AsyncStream<Data>
    public let stderr: AsyncStream<Data>

    private let stdoutContinuation: AsyncStream<Data>.Continuation
    private let stderrContinuation: AsyncStream<Data>.Continuation
    private let exitCode: Int32
    private let lock = NSLock()
    private var _route: AirTTYRoute
    private var _isClosed = false
    private var exitErrors: [any Error] = []

    public var route: AirTTYRoute { lock.airttySync { _route } }
    public var isClosed: Bool { lock.airttySync { _isClosed } }

    public init(sessionID: String, route: AirTTYRoute, stdoutChunks: [Data] = [], stderrChunks: [Data] = [], exitCode: Int32 = 0) {
        self.sessionID = sessionID; self._route = route; self.exitCode = exitCode
        let out = AsyncStream.makeStream(of: Data.self); let err = AsyncStream.makeStream(of: Data.self)
        self.stdout = out.stream; self.stdoutContinuation = out.continuation
        self.stderr = err.stream; self.stderrContinuation = err.continuation
        for chunk in stdoutChunks { out.continuation.yield(chunk) }; out.continuation.finish()
        for chunk in stderrChunks { err.continuation.yield(chunk) }; err.continuation.finish()
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func scriptExitError(_ error: any Error) { lock.airttySync { exitErrors.append(error) } }
    public func waitExit() async throws -> Int32 { try lock.airttySync { if let e = airttyPopFirst(&exitErrors) { throw e }; return exitCode } }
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
    public let lines: AsyncStream<String>

    private let continuation: AsyncStream<String>.Continuation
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
        let (stream, cont) = AsyncStream.makeStream(of: String.self)
        self.lines = stream; self.continuation = cont
        for line in initialLines { cont.yield(line) }
        if finishAfterInitial { cont.finish() }
    }

    func updateRoute(_ route: AirTTYRoute) { lock.airttySync { _route = route } }
    public func emitLine(_ line: String) { continuation.yield(line) }
    public func finishLines() { continuation.finish() }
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
            let entry = AirTTYTrustEntry(
                host: host, port: port, algorithm: algorithm,
                fingerprintSHA256: "SHA256:fake-\(host)-\(port)",
                publicKey: publicKey, source: .app, addedAt: now()
            )
            if let appIndex { entries[appIndex] = entry } else { entries.append(entry) }
        }
    }

    public func reset(host: String, port: Int) async throws {
        try lock.airttySync {
            if let error = airttyPopFirst(&errors) { throw error }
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
    public enum Operation: Hashable, Sendable { case test, generateKey, deployKey, cwd, agents }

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
        var testCalls: [TestCall] = []
        var keygenCalls: [KeygenCall] = []
        var deployKeyCalls: [DeployKeyCall] = []
        var cwdSessionIDs: [String] = []
        var agentsCallCount = 0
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

    public init() {}

    public var testCalls: [TestCall] { lock.airttySync { state.testCalls } }
    public var keygenCalls: [KeygenCall] { lock.airttySync { state.keygenCalls } }
    public var deployKeyCalls: [DeployKeyCall] { lock.airttySync { state.deployKeyCalls } }
    public var cwdSessionIDs: [String] { lock.airttySync { state.cwdSessionIDs } }
    public var agentsCallCount: Int { lock.airttySync { state.agentsCallCount } }

    public func scriptTestResults(_ results: [Result<AirTTYProbeReport, any Error>]) { lock.airttySync { state.testResults.append(contentsOf: results) } }
    public func scriptKeygenResults(_ results: [Result<AirTTYGeneratedKeyPair, any Error>]) { lock.airttySync { state.keygenResults.append(contentsOf: results) } }
    public func scriptDeployKeyResults(_ results: [Result<AirTTYDeployKeyResult, any Error>]) { lock.airttySync { state.deployKeyResults.append(contentsOf: results) } }
    public func scriptCWDResults(_ results: [Result<String, any Error>]) { lock.airttySync { state.cwdResults.append(contentsOf: results) } }
    public func scriptAgentsResults(_ results: [Result<[AirTTYAgentSocketCandidate], any Error>]) { lock.airttySync { state.agentsResults.append(contentsOf: results) } }
    public func enqueueError(_ error: any Error, for operation: Operation) { lock.airttySync { state.errors[operation, default: []].append(error) } }
    public func reset() { lock.airttySync { state = State() } }

    public func test(_ target: AirTTYTarget, sessionID: String?, timeoutSeconds: Int?, interactive: Bool) async throws -> AirTTYProbeReport {
        try lock.airttySync {
            state.testCalls.append(TestCall(target: target, sessionID: sessionID, timeoutSeconds: timeoutSeconds, interactive: interactive))
            if let error = state.popError(for: .test) { throw error }
            if let scripted = airttyPopFirst(&state.testResults) { return try scripted.get() }
            return AirTTYProbeReport(
                ok: true, tcpConnectMs: 5, jumpConnectMs: 0, sshHandshakeMs: 12, totalMs: 17,
                serverVersion: "SSH-2.0-FakeAirTTY", hostKeyAlgorithm: "ssh-ed25519",
                hostKeyFingerprint: "SHA256:fake-\(target.host)-\(target.port)",
                availableAuthMethods: ["publickey"], authenticated: true,
                remoteSystemSummary: "Linux fake 6.1", failedStage: "", error: "",
                stages: [
                    AirTTYProbeStage(name: "tcp", label: "TCP", status: "ok", durationMs: 5, detail: "connected"),
                    AirTTYProbeStage(name: "handshake", label: "SSH", status: "ok", durationMs: 12, detail: "authenticated"),
                ]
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

    public func deployKey(_ target: AirTTYTarget, publicKey: String, sessionID: String?, interactive: Bool) async throws -> AirTTYDeployKeyResult {
        try lock.airttySync {
            state.deployKeyCalls.append(DeployKeyCall(target: target, publicKey: publicKey, sessionID: sessionID, interactive: interactive))
            if let error = state.popError(for: .deployKey) { throw error }
            if let scripted = airttyPopFirst(&state.deployKeyResults) { return try scripted.get() }
            return AirTTYDeployKeyResult(ok: true, alreadyInstalled: false, fingerprint: "SHA256:fake-deployed-key", message: "deployed")
        }
    }

    public func cwd(sessionID: String) async throws -> String {
        try lock.airttySync {
            state.cwdSessionIDs.append(sessionID)
            if let error = state.popError(for: .cwd) { throw error }
            if let scripted = airttyPopFirst(&state.cwdResults) { return try scripted.get() }
            return "/home/fake"
        }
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
