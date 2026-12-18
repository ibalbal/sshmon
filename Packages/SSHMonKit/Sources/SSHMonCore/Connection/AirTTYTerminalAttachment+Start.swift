extension AirTTYTerminalAttachment {
    #if DEBUG
    func pauseStart(entry: (@Sendable () async -> Void)? = nil,
                    commit: (@Sendable () async -> Void)? = nil,
                    handle: (@Sendable () async -> Void)? = nil) {
        startBarrier = entry
        beforeCommit = commit
        handleBarrier = handle
    }
    #endif

    func stopRevokedLifecycle() async {
        guard let lifecycle, !lifecycle.whileLive() else { return }
        await detach()
    }

    public func start(_ intent: AirTTYTerminalOpenIntent) async {
        guard let permit = AirTTYTerminalStartPermit.standalone(intent) else { return }
        _ = await start(intent, permit: permit)
    }

    @discardableResult
    public func start(_ intent: AirTTYTerminalOpenIntent,
                      permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult {
        guard case .idle = phase else { return .alreadyStarted }
        #if DEBUG
        await startBarrier?()
        #endif
        guard case .idle = phase, !Task.isCancelled else { return .revoked }
        buffer.setOnConsumerCancel { [weak self] in Task { await self?.consumerAbandoned() } }
        #if DEBUG
        await beforeCommit?()
        #endif
        guard case .idle = phase, !Task.isCancelled else { return .revoked }
        return permit.commit(intent) {
            // commit holds the authority lock. Register the actual actor even when
            // a test observer wraps the transport. Invoke the stop outside that lock.
            if let lifetime = permit.lifetime {
                permit.authority.attachmentStops[lifetime.serial] = { [weak self] in
                    Task { await self?.stopRevokedLifecycle() }
                }
            }
            lifecycle = permit
            phase = .opening
            task = Task {
                await run(initialIntent: intent)
                return inputForwarder
            }
        }
    }
}
