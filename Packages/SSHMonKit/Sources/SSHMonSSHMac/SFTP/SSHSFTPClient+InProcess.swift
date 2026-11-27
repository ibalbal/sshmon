#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

extension SSHSFTPClient {
    public static func connectInProcess(
        configuration: SSHConnectionConfiguration,
        credentialStore: any CredentialsStoring = CredentialsStore(),
        interaction: @escaping SSHInteraction,
        backend: (any SSHInProcessCoreBackend)? = nil
    ) async throws -> (client: SSHSFTPClient, credentialWarning: Bool) {
        try SSHArguments.validate(configuration)
        guard let core = backend ?? SSHInProcessCoreRegistry.shared.backend else {
            throw SSHError.localPreparationFailed("内建进程内 SSH 引擎尚未就绪。")
        }
        let knownHosts = configuration.knownHostsPath.map { URL(fileURLWithPath: $0) } ?? SSHKnownHostsStore.defaultKnownHostsURL
        SSHKnownHostsStore.ensurePrepared(at: knownHosts)

        let inProcessClient = InProcessSSHClient(backend: core)
        let promptBridge = InProcessSSHClient.PromptBridge(
            client: inProcessClient,
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: false
        )
        promptBridge.start()

        let payload = NativeSSHConnectionPayload.from(configuration: configuration, credentialStore: credentialStore)
        let req = InProcessOpenSFTPRequest(
            transport: InProcessWireHelper.transportMode(for: configuration),
            connection: payload,
            peerNodeId: configuration.peerNodeID,
            isPeerSelfHost: false,
            promptSessionId: promptBridge.sessionID,
            timeoutSeconds: configuration.connectionTimeoutSeconds
        )

        let fd: Int32
        do {
            let reqJSON = try InProcessWireHelper.encodeJSON(req)
            fd = try await SSHBlockingExecutor.run(onCancel: { promptBridge.stop() }) {
                try core.openSFTPFD(requestJSON: reqJSON)
            }
        } catch {
            let bridgeReason = promptBridge.cancellationReason
            let redactedError = promptBridge.redact(error.localizedDescription)
            promptBridge.stop()
            if error is CancellationError || bridgeReason == .cancelled {
                throw SSHError.cancelled
            }
            if let bridgeReason {
                throw SSHConnectionFailure(reason: bridgeReason, stage: .authentication, redactedDiagnostic: redactedError)
            }
            let classified = NativeSSHErrorClassifier.classify(stderr: redactedError)
            throw SSHConnectionFailure(reason: classified, stage: .authentication, redactedDiagnostic: redactedError)
        }

        let client: SSHSFTPClient
        do {
            client = try makeSocketPairClient(fd: fd)
        } catch {
            promptBridge.stop()
            throw error
        }

        do {
            try await client.performHandshake()
            let persisted = promptBridge.persistSavedCredentials()
            promptBridge.stop()
            return (client, !persisted)
        } catch {
            let bridgeReason = promptBridge.cancellationReason
            let redacted = promptBridge.redact(error.localizedDescription)
            promptBridge.stop()
            client.close()
            if error is CancellationError || bridgeReason == .cancelled {
                throw SSHError.cancelled
            }
            if let bridgeReason {
                throw SSHConnectionFailure(reason: bridgeReason, stage: .authentication, redactedDiagnostic: redacted)
            }
            throw error
        }
    }

    public static func connectPeerDirectInProcess(
        peerNodeID: String,
        timeoutSeconds: Int = 30,
        backend: (any SSHInProcessCoreBackend)? = nil
    ) async throws -> SSHSFTPClient {
        guard MeshNodeIDValidator.isValid(peerNodeID) else {
            throw SSHError.invalidConfiguration("组网节点标识格式无效。")
        }
        guard let core = backend ?? SSHInProcessCoreRegistry.shared.backend else {
            throw SFTPError.peerDirectFailed("内建组网引擎尚未就绪。")
        }

        let req = InProcessOpenSFTPRequest(
            transport: "mesh_peer",
            connection: nil,
            peerNodeId: peerNodeID,
            isPeerSelfHost: true,
            promptSessionId: nil,
            timeoutSeconds: max(5, min(300, timeoutSeconds))
        )

        let fd: Int32
        do {
            let reqJSON = try InProcessWireHelper.encodeJSON(req)
            fd = try await SSHBlockingExecutor.run(onCancel: {}) {
                try core.openSFTPFD(requestJSON: reqJSON)
            }
        } catch {
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw Self.classifyPeerDirectFailure(stderr: error.localizedDescription, fallback: error)
        }

        let client = try makeSocketPairClient(fd: fd)
        do {
            try await client.performHandshake()
            return client
        } catch {
            client.close()
            if error is CancellationError {
                throw SFTPError.cancelled
            }
            throw Self.classifyPeerDirectFailure(stderr: error.localizedDescription, fallback: error)
        }
    }

    private static func makeSocketPairClient(fd: Int32) throws -> SSHSFTPClient {
        guard fd >= 0 else {
            throw SSHError.localPreparationFailed("内建 SSH 引擎返回了无效的 SFTP 通道描述符。")
        }
        let writeFD = Darwin.dup(fd)
        guard writeFD >= 0 else {
            Darwin.close(fd)
            throw SSHError.localPreparationFailed("无法复制 SFTP 通道描述符。")
        }
        let writeHandle = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
        let readHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return SSHSFTPClient(writeHandle: writeHandle, readHandle: readHandle)
    }
}
#endif
