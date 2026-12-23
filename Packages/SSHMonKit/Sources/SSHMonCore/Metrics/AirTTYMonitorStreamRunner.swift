import SSHMonShared
import Foundation

/// Collects one monitor stream and processes its samples in wire order.
public actor AirTTYMonitorStreamRunner {
    /// A policy decision delivered after the monitor route was established.
    public struct AccessEnded: LocalizedError, Sendable {
        public let denial: AirTTYConnError
        public var errorDescription: String? { denial.errorDescription }
    }

    private enum State {
        case idle
        case opening
        case streaming(any MonitorHandle)
    }

    private let defaults: AirTTYPreferences
    private let service: any ConnectionService
    private var state: State = .idle
    private var detailActive: Bool

    public init(service: any ConnectionService, detailInitiallyActive: Bool, defaults: AirTTYPreferences) {
        self.defaults = defaults
        self.service = service
        self.detailActive = detailInitiallyActive
    }

    public func run(
        target: AirTTYConnectionTarget,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext,
        /// Called once the monitor stream is live. Carries no session ID: dependent work borrows the shared grant.
        onOpen: @escaping @Sendable () async -> Void,
        onSessionState: @escaping @Sendable (AirTTYSessionState) async -> Void,
        onSessionSnapshot: @escaping @Sendable (AirTTYSessionSnapshot?) async -> Void,
        onSnapshot: @escaping @Sendable (LinuxMetricsSnapshot) async -> Void
    ) async throws {
        guard case .idle = state else { throw SSHError.alreadyRunning }
        state = .opening
        defer { state = .idle }

        let peerMetrics = target.peerService == .peer
        let initialDetail = detailActive
        let preferNetd = RemoteCollectorScript.preferDarwinNetd(in: defaults)
        let options = AirTTYMonitorOptions(
            basicScript: peerMetrics ? nil : RemoteCollectorScript.basic(preferDarwinNetd: preferNetd),
            slowScript: peerMetrics ? nil : RemoteCollectorScript.slow(preferDarwinNetd: preferNetd),
            detailInitiallyActive: initialDetail
        )
        let handle = try await service.openMonitor(
            target,
            options: options,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext
        )
        state = .streaming(handle)
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                if detailActive != initialDetail {
                    try await handle.setDetailActive(detailActive)
                }
                await onOpen()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    let routes = await service.events.session(handle.sessionID)
                    group.addTask {
                        var previous: AirTTYSessionSnapshot?
                        for await session in routes {
                            await onSessionSnapshot(session)
                            if let state = session?.state, state != previous?.state { await onSessionState(state) }
                            previous = session
                        }
                    }
                    defer { group.cancelAll() }
                    try await consume(handle, peerMetrics: peerMetrics, onSnapshot: onSnapshot)
                }
            } catch {
                await handle.close()
                if let denial = error as? AirTTYConnError, denial.code == .policyDenied {
                    throw AccessEnded(denial: denial)
                }
                throw error
            }
            await handle.close()
        } onCancel: {
            Task { await handle.close() }
        }
    }

    public func setDetailActive(_ active: Bool) async throws {
        guard active != detailActive else { return }
        detailActive = active
        if case .streaming(let handle) = state {
            try await handle.setDetailActive(active)
        }
    }

    private func consume(
        _ handle: any MonitorHandle,
        peerMetrics: Bool,
        onSnapshot: @Sendable (LinuxMetricsSnapshot) async -> Void
    ) async throws {
        var decoder = LinuxFrameDecoder()
        var processor = LinuxMetricsProcessor()
        for try await line in handle.lines {
            try Task.checkCancellation()
            var bytes = Data(line.utf8)
            bytes.append(10)
            let frames = try decoder.append(bytes)
            for frame in frames {
                if let snapshot = processor.process(frame, slowHibernated: !peerMetrics && !detailActive) {
                    await onSnapshot(snapshot)
                }
            }
        }
        try Task.checkCancellation()
        try decoder.finish()
    }
}
