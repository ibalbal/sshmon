#if os(macOS)
import Foundation
import os
import SSHMonCore
import SSHMonShared

/// Dedicated audited client for `POST /v1/agent/local-pty` (§13.5).
///
/// Guarantees:
/// - Negotiates `/v1/conn/hello` and enforces `pty.hosted` + `pty.sessions` capabilities before sending.
/// - Tracks the exact `beforeWrite` wire gate so any socket drop / EOF / timeout *after* request bytes
///   begin writing is surfaced as `.indeterminate` and NEVER automatically retried.
/// - Strictly requires HTTP 201 and decodes `{"session": ManagedPTYSessionInfo}` verifying `sessionId`
///   matches `request.sessionID`.
/// - Maps HTTP 409 Conflict strictly to `.conflict` (never treated as success).
public struct AirTTYLocalPTYClient: AirTTYLocalPTYLaunching, Sendable {
    public let socketPath: String
    public let stateDirectory: String?
    public let timeout: TimeInterval

    private let negotiator = AirTTYControlNegotiator { status, failure in
        MeshIPCError.apiError(
            statusCode: status,
            message: String(SSHOutputSanitizer.clean(failure.message).prefix(512))
        )
    }
    private let connectionProvider: (@Sendable (TimeInterval) throws -> Int32)?

    public init(
        socketPath: String = MeshIPCClient.defaultSocketPath(),
        stateDirectory: String? = DaemonSocketPathResolver.defaultStateDirectoryPath(),
        timeout: TimeInterval = 10
    ) {
        self.socketPath = socketPath
        self.stateDirectory = stateDirectory
        self.timeout = timeout
        self.connectionProvider = nil
    }

    public init(
        socketPath: String = "/tmp/sm-mesh-test/control.sock",
        timeout: TimeInterval = 10,
        connectionProvider: @escaping @Sendable (TimeInterval) throws -> Int32
    ) {
        self.socketPath = socketPath
        self.stateDirectory = nil
        self.timeout = timeout
        self.connectionProvider = connectionProvider
    }

    public func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        try request.validate()

        let wirePayload = LocalPTYCreateWireRequest(
            sessionId: request.sessionID.uuidString,
            cwd: request.cwd,
            command: request.command,
            args: request.args.isEmpty ? nil : request.args,
            env: request.env.isEmpty ? nil : request.env,
            term: request.term,
            cols: request.size.cols,
            rows: request.size.rows,
            writeMode: "exclusive",
            labels: request.labels.isEmpty ? nil : request.labels,
            injectHookEnv: request.injectHookEnv
        )
        let bodyData: Data
        do {
            bodyData = try MeshJSON.makeEncoder().encode(wirePayload)
        } catch {
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: "无法编码本地终端创建请求。")
        }

        let transport = makeTransport()
        let writeStarted = OSAllocatedUnfairLock(initialState: false)

        let response: AirTTYHTTPResponse
        let responseBody: Data
        do {
            response = try await negotiator.open(
                client: AirTTYHTTPClient(transport: transport),
                method: "POST",
                path: "/v1/agent/local-pty",
                headers: ["Content-Type": "application/json"],
                body: bodyData,
                timeout: timeout,
                maximumWireBytes: MeshIPCClient.maximumResponseBytes,
                requiredCapabilities: ["pty.hosted", "pty.sessions"],
                beforeWrite: {
                    writeStarted.withLock { $0 = true }
                }
            )
            defer { response.close() }
            responseBody = try await response.readBody(maxBytes: MeshIPCClient.maximumResponseBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapTransportError(error, writeStarted: writeStarted.withLock { $0 })
        }

        return try Self.decodeCreateResponse(
            statusCode: response.statusCode,
            body: responseBody,
            expectedSessionID: request.sessionID.uuidString
        )
    }

    // MARK: - Private Wire Helpers

    private func makeTransport() -> UnixSocketTransport {
        if let connectionProvider {
            let requestTimeout = timeout
            return UnixSocketTransport(socketPath: socketPath) {
                try connectionProvider(requestTimeout)
            }
        }
        return UnixSocketTransport(socketPath: socketPath, stateDirectory: stateDirectory)
    }

    private static func mapTransportError(
        _ error: any Error,
        writeStarted: Bool
    ) -> AirTTYLocalPTYLaunchError {
        if let connError = error as? AirTTYConnError {
            if connError.code == .upgradeRequired {
                return .upgradeRequired(connError)
            }
            if writeStarted {
                return .indeterminate(
                    message: "创建请求已发送，但控制连接结果未知：\(SSHOutputSanitizer.clean(connError.message))"
                )
            }
            switch connError.code {
            case .policyDenied, .daemonRejected:
                return .policyDenied(message: SSHOutputSanitizer.clean(connError.message))
            default:
                return .daemonUnavailable(message: SSHOutputSanitizer.clean(connError.message))
            }
        }

        if let ipcError = error as? MeshIPCError {
            switch ipcError {
            case .apiError(let statusCode, let message) where statusCode == 401 || statusCode == 403:
                return .policyDenied(message: message)
            case .apiError(_, let message):
                return writeStarted
                    ? .indeterminate(message: "创建请求已发送，但后台响应异常：\(message)")
                    : .daemonUnavailable(message: message)
            case .socketPermissionDenied, .peerUIDMismatch:
                return .policyDenied(message: "无权访问本地后台服务控制通道。")
            default:
                return writeStarted
                    ? .indeterminate(message: "创建请求已发送，但连接中断，请检查后台会话列表。")
                    : .daemonUnavailable(message: "本地后台服务不可用。")
            }
        }

        if writeStarted {
            return .indeterminate(message: "创建请求已发送，但未收到后台响应，请检查后台会话列表。")
        }

        if let socketError = error as? AirTTYSocketError {
            switch socketError {
            case .permissionDenied, .peerUIDMismatch:
                return .policyDenied(message: "无权访问本地后台服务控制套接字。")
            case .unavailable, .timedOut, .invalidSocketPath:
                return .daemonUnavailable(message: "本地后台服务不可用。")
            }
        }

        return .daemonUnavailable(message: SSHOutputSanitizer.clean(error.localizedDescription))
    }

    private static func decodeCreateResponse(
        statusCode: Int,
        body: Data,
        expectedSessionID: String
    ) throws -> AirTTYLocalPTYLaunchResult {
        if statusCode == 201 {
            let decoded: LocalPTYCreateWireResponse
            do {
                decoded = try MeshJSON.makeDecoder().decode(LocalPTYCreateWireResponse.self, from: body)
            } catch {
                throw AirTTYLocalPTYLaunchError.invalidResponse(
                    message: "本地终端创建响应格式无效。"
                )
            }
            let actualID = decoded.session.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !actualID.isEmpty, actualID == expectedSessionID else {
                throw AirTTYLocalPTYLaunchError.invalidResponse(
                    message: "后台返回的会话标识与请求不匹配。"
                )
            }
            return AirTTYLocalPTYLaunchResult(ptySessionID: actualID)
        }

        let cleanedMessage = extractErrorMessage(from: body, statusCode: statusCode)
        switch statusCode {
        case 409:
            throw AirTTYLocalPTYLaunchError.conflict(
                sessionID: expectedSessionID,
                message: cleanedMessage
            )
        case 401, 403:
            throw AirTTYLocalPTYLaunchError.policyDenied(message: cleanedMessage)
        case 412:
            let connError: AirTTYConnError
            do {
                connError = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: body)
            } catch {
                connError = AirTTYConnError(
                    code: .upgradeRequired,
                    message: cleanedMessage,
                    retryable: false,
                    stage: .channel,
                    upgrade: AirTTYUpgrade(
                        target: .localNetd,
                        requiredVersion: AirTTYProtocolHandshake.local.minProtocolVersion
                    )
                )
            }
            throw AirTTYLocalPTYLaunchError.upgradeRequired(connError)
        case 429:
            throw AirTTYLocalPTYLaunchError.maxSessions(message: cleanedMessage)
        case 400:
            let lower = cleanedMessage.lowercased()
            if lower.contains("max concurrent")
                || lower.contains("maxsessions")
                || lower.contains("max sessions")
                || lower.contains("memory budget")
                || lower.contains("quota") {
                throw AirTTYLocalPTYLaunchError.maxSessions(message: cleanedMessage)
            }
            if lower.contains("sandbox")
                || lower.contains("not permitted")
                || lower.contains("disabled")
                || lower.contains("denied") {
                throw AirTTYLocalPTYLaunchError.policyDenied(message: cleanedMessage)
            }
            throw AirTTYLocalPTYLaunchError.invalidRequest(message: cleanedMessage)
        case 404:
            throw AirTTYLocalPTYLaunchError.upgradeRequired(
                AirTTYConnError(
                    code: .upgradeRequired,
                    message: "本地后台服务版本过旧，不支持参数化本地终端。",
                    retryable: false,
                    stage: .channel,
                    upgrade: AirTTYUpgrade(
                        target: .localNetd,
                        requiredVersion: AirTTYProtocolHandshake.local.minProtocolVersion
                    )
                )
            )
        case 500...599:
            throw AirTTYLocalPTYLaunchError.daemonUnavailable(message: cleanedMessage)
        default:
            throw AirTTYLocalPTYLaunchError.invalidResponse(message: cleanedMessage)
        }
    }

    private static func extractErrorMessage(from body: Data, statusCode: Int) -> String {
        let fallback = String(decoding: body.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultMessage = fallback.isEmpty ? "请求失败（HTTP \(statusCode)）" : SSHOutputSanitizer.clean(fallback)
        do {
            let apiError = try JSONDecoder().decode(MeshAPIErrorResponse.self, from: body)
            let cleaned = String(SSHOutputSanitizer.clean(apiError.error).prefix(512))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? defaultMessage : cleaned
        } catch {
            return defaultMessage
        }
    }
}

extension MeshIPCClient: AirTTYLocalPTYLaunching {
    public func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        let client = AirTTYLocalPTYClient(socketPath: socketPath)
        return try await client.createLocalPTY(request)
    }
}

private struct LocalPTYCreateWireRequest: Encodable {
    let sessionId: String
    let cwd: String?
    let command: String?
    let args: [String]?
    let env: [String: String]?
    let term: String
    let cols: Int
    let rows: Int
    let writeMode: String
    let labels: [String: String]?
    let injectHookEnv: Bool
}

private struct LocalPTYCreateWireResponse: Decodable {
    struct Session: Decodable {
        let sessionId: String
    }

    let session: Session
}
#endif
