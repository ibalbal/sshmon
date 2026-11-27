#if os(macOS)
import Foundation
import SSHMonCore

public final class NativeSSHTerminalSessionHandle: @unchecked Sendable {
    public let sessionID: String
    public let serverID: String
    private let client: NativeSSHClient
    private let promptBridge: NativeSSHClient.PromptBridge
    private let lock = NSLock()
    private var active = true

    init(
        sessionID: String,
        serverID: String,
        client: NativeSSHClient,
        promptBridge: NativeSSHClient.PromptBridge
    ) {
        self.sessionID = sessionID
        self.serverID = serverID
        self.client = client
        self.promptBridge = promptBridge
    }

    public var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    public func stopPrompts() {
        promptBridge.stop()
    }

    public func cancel() {
        lock.lock()
        active = false
        lock.unlock()
        promptBridge.stop()
    }

    public func measureRTT(timeoutMs: Int = 3_000) async -> Int? {
        guard isActive else { return nil }
        guard let response = try? await client.measureRTT(serverID: serverID, timeoutMs: timeoutMs),
              response.ok else {
            return nil
        }
        return response.rttMs
    }

    deinit {
        cancel()
    }
}

public enum NativeSSHTerminalLauncher {
    public static func prepare(
        configuration: SSHConnectionConfiguration,
        netdURL: URL,
        controlSocket: String,
        cols: Int = 80,
        rows: Int = 24,
        credentialStore: any CredentialsStoring = CredentialsStore(),
        interaction: @escaping SSHInteraction
    ) async throws -> (
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        handle: NativeSSHTerminalSessionHandle
    ) {
        try await prepare(
            configuration: configuration,
            netdURL: netdURL,
            controlSocket: controlSocket,
            cols: cols,
            rows: rows,
            credentialStore: credentialStore,
            interaction: interaction,
            clientOverride: nil
        )
    }

    static func prepare(
        configuration: SSHConnectionConfiguration,
        netdURL: URL,
        controlSocket: String,
        cols: Int,
        rows: Int,
        credentialStore: any CredentialsStoring,
        interaction: @escaping SSHInteraction,
        clientOverride: NativeSSHClient?
    ) async throws -> (
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        handle: NativeSSHTerminalSessionHandle
    ) {
        try SSHArguments.validate(configuration)
        guard !controlSocket.isEmpty,
              !controlSocket.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) else {
            throw SSHError.invalidConfiguration("本地组网控制套接字路径无效。")
        }
        guard FileManager.default.isExecutableFile(atPath: netdURL.path) else {
            throw SSHError.localPreparationFailed("找不到内建 SSH 引擎组件 sshmon-netd。")
        }

        let client = clientOverride ?? NativeSSHClient(socketPath: controlSocket)
        let promptBridge = NativeSSHClient.PromptBridge(
            client: client,
            configuration: configuration,
            credentialStore: credentialStore,
            interaction: interaction,
            persistImmediately: true
        )
        promptBridge.start()

        do {
            let safeCols = max(20, min(500, cols))
            let safeRows = max(5, min(200, rows))
            let ticketResponse = try await client.createSessionTicket(
                kind: "pty",
                configuration: configuration,
                cols: safeCols,
                rows: safeRows,
                term: "xterm-256color",
                promptSessionID: promptBridge.sessionID,
                credentialStore: credentialStore,
                timeoutSeconds: configuration.connectionTimeoutSeconds
            )
            guard !ticketResponse.ticket.isEmpty else {
                promptBridge.stop()
                throw SSHError.localPreparationFailed("内建 SSH 引擎未返回有效终端票据。")
            }

            let environment = sanitizedEnvironment()
            let handle = NativeSSHTerminalSessionHandle(
                sessionID: promptBridge.sessionID,
                serverID: configuration.identifier,
                client: client,
                promptBridge: promptBridge
            )
            return (
                executablePath: netdURL.path,
                arguments: [
                    "ssh-pty",
                    "--control-socket", controlSocket,
                    "--ticket", ticketResponse.ticket
                ],
                environment: environment,
                handle: handle
            )
        } catch {
            promptBridge.stop()
            throw error
        }
    }

    public static func sanitizedEnvironment(
        _ base: [String: String] = ProcessInfo.processInfo.environment,
        preferredLang: String = "en_US.UTF-8"
    ) -> [String: String] {
        var environment = base
        for key in Array(environment.keys)
            where key.hasPrefix("SSHMON_ASKPASS_") || key == "SSH_ASKPASS" || key.hasPrefix("LC_") || key == "LANG" {
            environment.removeValue(forKey: key)
        }
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        let safeLang = SSHInteractiveConnection.isValidLocaleIdentifier(preferredLang) ? preferredLang : "en_US.UTF-8"
        environment["LANG"] = safeLang
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        return environment
    }
}
#endif
