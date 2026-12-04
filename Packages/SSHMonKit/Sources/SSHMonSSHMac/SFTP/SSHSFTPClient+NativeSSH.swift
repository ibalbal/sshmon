#if os(macOS)
import Foundation
import SSHMonCore

extension SSHSFTPClient {
    public static func connectNativeSSH(
        configuration: SSHConnectionConfiguration,
        netdURL: URL,
        controlSocket: String,
        credentialStore: any CredentialsStoring = CredentialsStore(),
        interaction: @escaping SSHInteraction
    ) async throws -> (client: SSHSFTPClient, credentialWarning: Bool) {
        try SSHArguments.validate(configuration)
        guard !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw SSHError.invalidConfiguration("本地组网控制套接字路径无效。")
        }
        guard FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw SSHError.localPreparationFailed("找不到内建 SSH 引擎组件 sshmon-netd。")
        }

        var bulkConfig = configuration
        if bulkConfig.poolLane == nil {
            bulkConfig.poolLane = "bulk"
        }
        let nativeClient = NativeSSHClient(socketPath: controlSocket)
        let promptBridge = NativeSSHClient.PromptBridge(
            client: nativeClient,
            configuration: bulkConfig,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: false
        )
        promptBridge.start()

        let ticketResponse: NativeSSHTicketResponse
        do {
            ticketResponse = try await nativeClient.createSessionTicket(
                kind: "sftp",
                configuration: bulkConfig,
                promptSessionID: promptBridge.sessionID,
                credentialStore: credentialStore,
                timeoutSeconds: configuration.connectionTimeoutSeconds
            )
            guard !ticketResponse.ticket.isEmpty else {
                throw SSHError.localPreparationFailed("内建 SSH 引擎未返回有效 SFTP 票据。")
            }
        } catch {
            promptBridge.stop()
            throw error
        }

        let proc = Process()
        proc.executableURL = netdURL
        proc.arguments = [
            "ssh-sftp",
            "--control-socket", controlSocket,
            "--ticket", ticketResponse.ticket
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
            promptBridge.stop()
            try? input.fileHandleForReading.close(); try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
            try? err.fileHandleForReading.close(); try? err.fileHandleForWriting.close()
            throw SSHError.localPreparationFailed(error.localizedDescription)
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        let stderrBuffer = SSHMonitorBuffer()
        let errRead = err.fileHandleForReading
        let errFinished = NativeSFTPCompletionFlag()
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? errRead.close()
                errFinished.markDone()
            }
            while let chunk = SSHStreamPipe.readChunk(from: errRead, maxBytes: 4_096) {
                stderrBuffer.append(chunk)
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
            let persisted = promptBridge.persistSavedCredentials()
            promptBridge.stop()
            return (client, !persisted)
        } catch {
            for _ in 0..<8 {
                if errFinished.isDone { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let bridgeReason = promptBridge.cancellationReason
            let redactedStderr = promptBridge.redact(stderrBuffer.string)
            promptBridge.stop()
            client.close()
            if error is CancellationError || bridgeReason == .cancelled {
                throw SSHError.cancelled
            }
            if let bridgeReason {
                throw SSHConnectionFailure(
                    reason: bridgeReason,
                    stage: .authentication,
                    redactedDiagnostic: redactedStderr
                )
            }
            let classified = NativeSSHErrorClassifier.classify(stderr: redactedStderr)
            if classified == .hostKeyChanged || classified == .hostTrustFailed || classified == .authenticationFailed || !redactedStderr.isEmpty {
                throw SSHConnectionFailure(
                    reason: classified,
                    stage: .authentication,
                    redactedDiagnostic: redactedStderr
                )
            }
            throw error
        }
    }
}

private final class NativeSFTPCompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func markDone() {
        lock.lock(); done = true; lock.unlock()
    }

    var isDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return done
    }
}
#endif
