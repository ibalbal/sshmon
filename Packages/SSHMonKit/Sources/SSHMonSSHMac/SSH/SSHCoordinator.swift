#if os(macOS)
import Foundation
import SSHMonCore

public actor SSHCoordinator {
    private let service: any ConnectionService
    private let monitorRunner: AirTTYMonitorStreamRunner

    public init(service: any ConnectionService, detailInitiallyActive: Bool = false) {
        self.service = service
        self.monitorRunner = AirTTYMonitorStreamRunner(service: service, detailInitiallyActive: detailInitiallyActive)
    }

    public func run(
        configuration: SSHConnectionConfiguration,
        script: String,
        timeout: TimeInterval,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> SSHCommandResult {
        guard timeout.isFinite, timeout > 0, timeout <= Double(AirTTYConnectionWireConstants.execMaxTimeoutSeconds) else {
            throw SSHError.invalidConfiguration("采集脚本或任务时限无效。")
        }
        let target = try configuration.connectionTarget()
        return try await service.exec(
            target, command: script, timeoutSeconds: Int(timeout.rounded(.up)), interactive: interactive,
            requestContext: requestContext
        )
    }

    public func monitor(
        configuration: SSHConnectionConfiguration,
        peerNodeID: String?,
        interactive: Bool,
        requestContext: AirTTYConnectionRequestContext,
        onOpen: @escaping @Sendable (AirTTYTarget) async -> Void,
        onSessionState: @escaping @Sendable (AirTTYSessionState) async -> Void,
        onSessionSnapshot: @escaping @Sendable (AirTTYSessionSnapshot?) async -> Void,
        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) async -> Void
    ) async throws {
        let target = try configuration.connectionTarget(peerNodeID: peerNodeID)
        try await monitorRunner.run(
            target: target, interactive: interactive, requestContext: requestContext, onOpen: onOpen, onSessionState: onSessionState,
            onSessionSnapshot: onSessionSnapshot, onSnapshot: onSnapshot
        )
    }

    public func setDetailActive(_ active: Bool) async throws {
        try await monitorRunner.setDetailActive(active)
    }
}
#endif
