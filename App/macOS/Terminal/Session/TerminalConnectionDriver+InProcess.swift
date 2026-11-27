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
        syncViewportBeforeStart: @escaping @MainActor () -> Void,
        onConnected: @escaping @MainActor (_ credentialWarning: Bool) -> Void,
        onFailed: @escaping @MainActor (_ errorMessage: String) -> Void,
        onDisconnected: (@MainActor (_ exitCode: Int32, _ errorMessage: String?) -> Void)?
    ) throws {
        syncViewportBeforeStart()
        let initialCols = max(20, terminal.getTerminal().cols)
        let initialRows = max(5, terminal.getTerminal().rows)

        let session = InProcessSSHTerminalSession()
        inProcessSession = session
        terminal.inProcessCallbacks = SSHShellView.InProcessTerminalCallbacks(
            isRunning: { [weak session] in session?.isActive == true },
            sendData: { [weak session] bytes in _ = session?.send(bytes) },
            resize: { [weak session] cols, rows in _ = session?.resize(cols: cols, rows: rows) },
            terminate: { [weak session] in session?.close() }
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
                    _ = session?.resize(
                        cols: max(20, terminal.getTerminal().cols),
                        rows: max(5, terminal.getTerminal().rows)
                    )
                    onConnected(false)
                    if focusOnConnect {
                        terminal.window?.makeFirstResponder(terminal)
                    }
                }
            }
        }

        let handleOutput: @Sendable ([UInt8]) -> Void = { [weak self, weak terminal, weak session] bytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let terminal,
                          self.generation == current,
                          self.inProcessSession === session else { return }
                    terminal.receiveInProcessOutput(bytes)
                }
            }
        }

        let handleClosed: @Sendable (Int32, String?) -> Void = { [weak self, weak terminal, weak session] exitCode, errorMessage in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let terminal,
                          self.generation == current,
                          self.inProcessSession === session else { return }
                    terminal.inProcessCallbacks = nil
                    self.inProcessSession = nil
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
                    meshControlSocket: nil,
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
                    onOutput: handleOutput,
                    onClosed: handleClosed
                )
            }
        } catch {
            terminal.inProcessCallbacks = nil
            session.close()
            if inProcessSession === session {
                inProcessSession = nil
            }
            throw error
        }
    }
}
