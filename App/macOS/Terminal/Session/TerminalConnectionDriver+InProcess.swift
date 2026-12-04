import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension TerminalConnectionDriver {
    @MainActor
    private final class InProcessConnectFlag {
        var connected = false
    }

    func startInProcessConnection(
        generation current: UUID,
        terminal: SSHShellView,
        focusOnConnect: Bool,
        allowsAuthenticationInteraction: Bool,
        meshControlSocket: String? = nil,
        syncViewportBeforeStart: @escaping @MainActor () -> Void,
        onConnected: @escaping @MainActor (_ credentialWarning: Bool) -> Void,
        onLinkTypeChanged: (@MainActor (_ linkType: MeshLinkType) -> Void)?,
        onFailed: @escaping @MainActor (_ errorMessage: String) -> Void,
        onDisconnected: (@MainActor (_ exitCode: Int32, _ errorMessage: String?) -> Void)?
    ) throws {
        syncViewportBeforeStart()
        let initialCols = max(20, terminal.getTerminal().cols)
        let initialRows = max(5, terminal.getTerminal().rows)

        inProcessOutputCoalescer?.invalidate()
        inProcessOutputCoalescer = nil

        let session = InProcessSSHTerminalSession()
        inProcessSession = session

        let coalescer = TerminalOutputCoalescer(
            maxBatchBytes: TerminalOutputCoalescer.defaultMaxBatchBytes,
            timeSliceNanoseconds: TerminalOutputCoalescer.defaultTimeSliceNanoseconds,
            highWaterBytes: TerminalOutputCoalescer.defaultHighWaterBytes,
            deliveryQueue: .main
        )
        coalescer.setBatchHandler { [weak self, weak terminal, weak session] batch in
            MainActor.assumeIsolated {
                guard let self, let terminal,
                      self.generation == current,
                      self.inProcessSession === session else { return }
                terminal.receiveInProcessOutput(batch)
            }
        }
        inProcessOutputCoalescer = coalescer

        terminal.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { [weak session] in session?.isActive == true },
            sendData: { [weak session] bytes in _ = session?.send(bytes) },
            resize: { [weak session] cols, rows in _ = session?.resize(cols: cols, rows: rows) },
            terminate: { [weak session, weak coalescer] in
                coalescer?.invalidate()
                session?.close()
            }
        )

        let flag = InProcessConnectFlag()
        let handleConnected: @Sendable () -> Void = { [weak self, weak terminal, weak session] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let terminal,
                          self.generation == current,
                          self.inProcessSession === session else { return }
                    guard !flag.connected else { return }
                    flag.connected = true
                    let currentCols = max(20, terminal.getTerminal().cols)
                    let currentRows = max(5, terminal.getTerminal().rows)
                    if currentCols != initialCols || currentRows != initialRows {
                        terminal.syncPtyWindowSizeIfNeeded(force: true)
                    } else {
                        terminal.lastSyncedPtyDimensions = (cols: initialCols, rows: initialRows)
                    }
                    onConnected(false)
                    if focusOnConnect {
                        terminal.requestFocusWhenAttached()
                    }
                }
            }
        }

        let handleLinkTypeChanged: @Sendable (MeshLinkType) -> Void = { [weak self, weak session] linkType in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self,
                          self.generation == current,
                          self.inProcessSession === session else { return }
                    self.authoritativeStreamLinkType = linkType
                    onLinkTypeChanged?(linkType)
                }
            }
        }

        let handleOutput: @Sendable ([UInt8]) -> Void = { [weak coalescer] bytes in
            coalescer?.enqueue(bytes)
        }

        let handleClosed: @Sendable (Int32, String?) -> Void = { [weak self, weak terminal, weak session, weak coalescer] exitCode, errorMessage in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let terminal,
                          self.generation == current,
                          self.inProcessSession === session else { return }
                    coalescer?.flushSynchronously()
                    coalescer?.invalidate()
                    if self.inProcessOutputCoalescer === coalescer {
                        self.inProcessOutputCoalescer = nil
                    }
                    terminal.inProcessCallbacks = nil
                    self.inProcessSession = nil
                    self.authoritativeStreamLinkType = nil
                    self.stopLatencyMonitoring()
                    terminal.acceptsShellInput = false
                    if !flag.connected {
                        let cleaned = SSHOutputSanitizer.clean(errorMessage ?? "终端连接失败")
                        onFailed(cleaned.isEmpty ? "终端连接失败" : cleaned)
                    } else if let onDisconnected {
                        onDisconnected(exitCode, errorMessage)
                    } else {
                        terminal.processDelegate?.processTerminated(source: terminal, exitCode: exitCode)
                    }
                }
            }
        }

        do {
            if isPeerDirect, let peerNodeID = server.peerNodeID {
                try session.connectPeerDirect(
                    peerNodeID: peerNodeID,
                    cols: initialCols,
                    rows: initialRows,
                    onConnected: handleConnected,
                    onLinkTypeChanged: handleLinkTypeChanged,
                    onOutput: handleOutput,
                    onClosed: handleClosed
                )
            } else {
                let directBypassTUN = server.peerNodeID == nil
                    && server.tunBypassPolicy.resolvesToBypass(globalEnabled: RuntimeOptions.preferredSSHBypassTUNEnabled())
                let allowSaved = useSavedCredentials()
                var configuration = server.sshConfiguration(
                    useSavedCredentials: allowSaved,
                    allowsAuthenticationInteraction: allowsAuthenticationInteraction,
                    jumpHost: jumpHost,
                    netdURL: nil,
                    meshControlSocket: meshControlSocket,
                    bypassTUN: directBypassTUN
                )
                configuration.engineMode = .native
                configuration.jumpUsesSavedCredentials = allowSaved
                let authPresenter = presenter
                let scope = authenticationScope
                try session.connect(
                    configuration: configuration,
                    cols: initialCols,
                    rows: initialRows,
                    credentialStore: CredentialsStore(allowInteraction: allowsAuthenticationInteraction),
                    interaction: { request in
                        guard allowsAuthenticationInteraction else { return .requireUserInteraction }
                        return await authPresenter.respond(to: request, hostID: scope)
                    },
                    onConnected: handleConnected,
                    onLinkTypeChanged: handleLinkTypeChanged,
                    onOutput: handleOutput,
                    onClosed: handleClosed
                )
            }
        } catch {
            coalescer.invalidate()
            if inProcessOutputCoalescer === coalescer {
                inProcessOutputCoalescer = nil
            }
            terminal.inProcessCallbacks = nil
            session.close()
            if inProcessSession === session {
                inProcessSession = nil
            }
            throw error
        }
    }
}
