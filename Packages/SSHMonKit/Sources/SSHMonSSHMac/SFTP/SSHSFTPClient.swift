#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// macOS SFTP client backed by the shared `SSHMonCore.SFTPStreamClient` engine (`limits@openssh.com`
/// up to 256 KiB chunks, BDP-adaptive 4–8 MiB sliding window, and `.sshmon-part` download resume),
/// adding macOS `Process` / `SSHInteractiveConnection` / `sshmon-netd` transport factories.
public final class SSHSFTPClient: @unchecked Sendable {
    public static let maxPacketLength: UInt32 = SFTPStreamClient.defaultMaxPacketLength
    public static let transferChunkSize: Int = SFTPStreamClient.fallbackWriteChunkSize
    public static let readChunkSize: Int = SFTPStreamClient.fallbackReadChunkSize
    public static let maxPipelineDepth: Int = SFTPStreamClient.minPipelineDepth
    public static let maxEditableTextBytes: UInt64 = SFTPStreamClient.maxEditableTextBytes

    public let coreClient: SFTPStreamClient
    let process: Process?
    let ownedConnection: SSHInteractiveConnection?

    public init(
        writeHandle: FileHandle,
        readHandle: FileHandle,
        errorHandle: FileHandle? = nil,
        process: Process? = nil,
        ownedConnection: SSHInteractiveConnection? = nil
    ) {
        self.process = process
        self.ownedConnection = ownedConnection
        self.coreClient = SFTPStreamClient(
            writeHandle: writeHandle,
            readHandle: readHandle,
            errorHandle: errorHandle,
            livenessCheck: {
                if let process, !process.isRunning { return false }
                return true
            },
            onClose: {
                if let process, process.isRunning {
                    process.terminate()
                }
                ownedConnection?.cancel()
            }
        )
    }

    public init(coreClient: SFTPStreamClient) {
        self.coreClient = coreClient
        self.process = nil
        self.ownedConnection = nil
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

    public var isConnected: Bool { coreClient.isConnected }
    public var negotiatedLimits: SFTPServerLimits? { coreClient.negotiatedLimits }
    public var transferMetrics: SFTPTransferMetrics { coreClient.transferMetrics }
    public var effectiveReadChunkSize: Int { coreClient.effectiveReadChunkSize }
    public var effectiveWriteChunkSize: Int { coreClient.effectiveWriteChunkSize }

    public func performHandshake() async throws {
        try await coreClient.performHandshake()
    }

    public func hintLinkRTTMilliseconds(_ rttMilliseconds: Int) {
        coreClient.hintLinkRTTMilliseconds(rttMilliseconds)
    }

    public func close() {
        coreClient.close()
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
