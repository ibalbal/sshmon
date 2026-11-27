#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// Pure-Swift SFTP v3 binary client operating over standard input/output pipes
/// (such as `/usr/bin/ssh ... -s sftp` or `/usr/libexec/sftp-server`).
public final class SSHSFTPClient: @unchecked Sendable {
    public static let maxPacketLength: UInt32 = 4 * 1_024 * 1_024
    public static let transferChunkSize: Int = 65_536
    public static let readChunkSize: Int = 32_768
    public static let maxPipelineDepth: Int = 8
    public static let maxEditableTextBytes: UInt64 = 512 * 1_024

    static let openRead: UInt32 = 0x0000_0001
    static let openWrite: UInt32 = 0x0000_0002
    static let openCreate: UInt32 = 0x0000_0008
    static let openTruncate: UInt32 = 0x0000_0010

    let writeHandle: FileHandle
    let readHandle: FileHandle
    let errorHandle: FileHandle?
    let process: Process?
    let ownedConnection: SSHInteractiveConnection?

    let lock = NSLock()
    let writeLock = NSLock()
    var nextRequestID: UInt32 = 1
    var closed = false
    var handlesClosed = false
    var handshakeCompleted = false
    var supportsPosixRename = false
    var handshakeWaiter: CheckedContinuation<(UInt8, Data), Error>?
    var pendingRequests: [UInt32: CheckedContinuation<(UInt8, Data), Error>] = [:]

    public init(
        writeHandle: FileHandle,
        readHandle: FileHandle,
        errorHandle: FileHandle? = nil,
        process: Process? = nil,
        ownedConnection: SSHInteractiveConnection? = nil
    ) {
        self.writeHandle = writeHandle
        self.readHandle = readHandle
        self.errorHandle = errorHandle
        self.process = process
        self.ownedConnection = ownedConnection
        _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        var noSigPipe: Int32 = 1
        _ = setsockopt(writeHandle.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        startReaderLoop()
    }

    public static func connect(
        configuration: SSHConnectionConfiguration,
        helperURL: URL,
        credentialStore: any CredentialsStoring = CredentialsStore(),
        interaction: @escaping SSHInteraction
    ) async throws -> (client: SSHSFTPClient, credentialWarning: Bool) {
        let transport = try SSHInteractiveConnection(
            configuration: configuration,
            helperURL: helperURL,
            credentialStore: credentialStore,
            needsLocaleNegotiation: false,
            interaction: interaction
        )
        do {
            let launch = try await transport.connect()
            let (proc, input, output, err) = try transport.makeSFTPSubsystemProcess()
            do {
                try proc.run()
            } catch {
                try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
                try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
                throw SSHError.localPreparationFailed(error.localizedDescription)
            }
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? err.fileHandleForWriting.close()
            // Drain stderr asynchronously so stderr pipe never fills up.
            let errRead = err.fileHandleForReading
            DispatchQueue.global(qos: .utility).async {
                defer { try? errRead.close() }
                while SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) != nil {}
            }
            let client = SSHSFTPClient(
                writeHandle: input.fileHandleForWriting,
                readHandle: output.fileHandleForReading,
                errorHandle: nil,
                process: proc,
                ownedConnection: transport
            )
            try await client.performHandshake()
            return (client, launch.credentialWarning)
        } catch {
            transport.cancel()
            throw error
        }
    }

    /// Attaches a fresh SFTP subsystem stream onto an already-authenticated terminal
    /// ControlMaster without taking ownership of its lifecycle (avoiding duplicate 2FA prompts).
    public static func connectReusing(existingConnection: SSHInteractiveConnection) async throws -> SSHSFTPClient {
        guard await existingConnection.checkAlive() else {
            throw SSHError.connectionFailed
        }
        let (proc, input, output, err) = try existingConnection.makeSFTPSubsystemProcess()
        do {
            try proc.run()
        } catch {
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        let errRead = err.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { try? errRead.close() }
            while SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) != nil {}
        }
        let client = SSHSFTPClient(
            writeHandle: input.fileHandleForWriting,
            readHandle: output.fileHandleForReading,
            errorHandle: nil,
            process: proc,
            ownedConnection: nil
        )
        do {
            try await client.performHandshake()
            return client
        } catch {
            client.close()
            throw error
        }
    }

    public static func connectPeerDirect(
        peerNodeID: String,
        netdURL: URL,
        controlSocket: String
    ) async throws -> SSHSFTPClient {
        guard MeshNodeIDValidator.isValid(peerNodeID) else {
            throw SSHError.invalidConfiguration("组网节点标识格式无效。")
        }
        guard !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw SSHError.invalidConfiguration("本地组网控制套接字路径无效。")
        }
        guard FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw SSHError.localPreparationFailed("找不到组网辅助组件 sshmon-netd。")
        }

        let proc = Process()
        proc.executableURL = netdURL
        proc.arguments = [
            "attach-sftp",
            "--control-socket", controlSocket,
            "--peer", peerNodeID
        ]
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        env["SSH_ASKPASS_REQUIRE"] = "never"
        env.removeValue(forKey: "SSH_ASKPASS")
        env.removeValue(forKey: "SSHMON_ASKPASS_TOKEN")
        env.removeValue(forKey: "SSHMON_ASKPASS_SOCKET")
        proc.environment = env

        let input = Pipe()
        let output = Pipe()
        let err = Pipe()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = err

        do {
            try proc.run()
        } catch {
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        let stderrCollector = PeerSFTPStderrCollector()
        let errRead = err.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? errRead.close()
                stderrCollector.markFinished()
            }
            while let chunk = SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) {
                stderrCollector.append(chunk)
            }
        }

        let client = SSHSFTPClient(
            writeHandle: input.fileHandleForWriting,
            readHandle: output.fileHandleForReading,
            errorHandle: nil,
            process: proc,
            ownedConnection: nil
        )

        do {
            try await client.performHandshake()
            return client
        } catch {
            if error is CancellationError {
                client.close()
                throw SFTPError.cancelled
            }
            for _ in 0..<8 {
                if stderrCollector.isFinished { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let capturedStderr = stderrCollector.string
            client.close()
            throw Self.classifyPeerDirectFailure(stderr: capturedStderr, fallback: error)
        }
    }

    public static func classifyPeerDirectFailure(stderr: String, fallback: Error) -> SFTPError {
        let cleaned = SSHOutputSanitizer.clean(stderr)
            .replacingOccurrences(of: "sshmon-netd attach-sftp:", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = cleaned.lowercased()
        if lower.contains("http 404") || lower.contains("404 page not found") {
            return .localMeshDaemonOutdated
        }
        if lower.contains("unsupported stream kind") || lower.contains("unknown stream kind") || lower.contains("unknown subcommand") {
            return .peerDirectFailed("对端或本机组件版本较旧，升级 SSH Mon 后即可使用直连 SFTP。")
        }
        if lower.contains("self-policy") || lower.contains("host pty") {
            return .peerDirectFailed("对端未开启本机终端 / SFTP 访问权限（请在组网设置或分享权限中开启终端访问）。")
        }
        if lower.contains("grantticket") || lower.contains("unauthorized") || lower.contains("revoked") {
            return .peerDirectFailed("组网访问授权无效或已被撤销，无法建立直连 SFTP。")
        }
        if lower.contains("maxsessions") || lower.contains("session limit") || lower.contains("max sessions") {
            return .peerDirectFailed("已达到该分享授权的最大并发会话数上限。")
        }
        if lower.contains("control socket") {
            return .peerDirectFailed("本地组网守护进程（sshmon-netd）尚未就绪。")
        }
        if !cleaned.isEmpty {
            return .peerDirectFailed("直连 SFTP 连接失败：\(cleaned)")
        }
        if let sftpErr = fallback as? SFTPError {
            return sftpErr
        }
        return .peerDirectFailed(SSHOutputSanitizer.clean(fallback.localizedDescription))
    }

    public var isConnected: Bool {
        lock.lock()
        let active = !closed && handshakeCompleted
        lock.unlock()
        if let process, !process.isRunning { return false }
        return active
    }

    public func performHandshake() async throws {
        var initWriter = SFTPBufferWriter()
        initWriter.writeUInt32(3)
        let packet = initWriter.framedPacket(type: .initialize)

        let (respType, payload): (UInt8, Data) = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(throwing: SFTPError.disconnected)
                return
            }
            handshakeWaiter = continuation
            lock.unlock()
            do {
                try writeRaw(packet)
            } catch {
                lock.lock()
                let waiter = handshakeWaiter
                handshakeWaiter = nil
                lock.unlock()
                waiter?.resume(throwing: error)
            }
        }

        guard respType == SFTPPacketType.version.rawValue else {
            throw SFTPError.protocolViolation("握手响应类型无效 (\(respType))")
        }
        var reader = SFTPBufferReader(payload)
        let serverVersion = try reader.readUInt32()
        guard serverVersion >= 3 else {
            throw SFTPError.protocolViolation("不支持的远端 SFTP 协议版本 (v\(serverVersion))")
        }
        var posixRename = false
        while reader.remaining > 0 {
            guard let extName = try? reader.readString(), let extData = try? reader.readString() else { break }
            if extName == "posix-rename@openssh.com" && extData == "1" {
                posixRename = true
            }
        }
        lock.withLock {
            handshakeCompleted = true
            supportsPosixRename = posixRename
        }
    }

    public func close() {
        failAllPending(with: SFTPError.disconnected)
        let shouldCloseHandles = lock.withLock { () -> Bool in
            if handlesClosed { return false }
            handlesClosed = true
            return true
        }
        if shouldCloseHandles {
            let readFD = readHandle.fileDescriptor
            if readFD >= 0 {
                _ = Darwin.shutdown(readFD, SHUT_RDWR)
            }
            try? writeHandle.close()
            try? readHandle.close()
            try? errorHandle?.close()
        }
        if let process, process.isRunning {
            process.terminate()
        }
        ownedConnection?.cancel()
    }

    deinit {
        close()
    }

}

private final class PeerSFTPStderrCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var finished = false

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        let remaining = 16_384 - data.count
        guard remaining > 0 else { return }
        data.append(chunk.prefix(remaining))
    }

    func markFinished() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    var string: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
