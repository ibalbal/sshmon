import SSHMonShared
#if os(macOS)
import Foundation
import SSHMonCore

public actor SSHCoordinator {
    private let service: any ConnectionService
    private let monitorRunner: AirTTYMonitorStreamRunner

    public init(service: any ConnectionService, detailInitiallyActive: Bool = false, defaults: AirTTYPreferences) {
        self.service = service
        self.monitorRunner = AirTTYMonitorStreamRunner(service: service, detailInitiallyActive: detailInitiallyActive, defaults: defaults)
    }

    public func monitor(
        target: AirTTYConnectionTarget,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext,
        onOpen: @escaping @Sendable () async -> Void,
        onSessionState: @escaping @Sendable (AirTTYSessionState) async -> Void,
        onSessionSnapshot: @escaping @Sendable (AirTTYSessionSnapshot?) async -> Void,
        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) async -> Void
    ) async throws {
        try await monitorRunner.run(
            target: target,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext,
            onOpen: onOpen,
            onSessionState: onSessionState,
            onSessionSnapshot: onSessionSnapshot,
            onSnapshot: onSnapshot
        )
    }

    public func setDetailActive(_ active: Bool) async throws {
        try await monitorRunner.setDetailActive(active)
    }
}
#endif
