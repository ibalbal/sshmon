import Foundation

extension TerminalSessionTransportWriter {
    // MARK: - Single Serial Transport Event Consumer (Off-MainActor)

    static func runEventReader(
        transport: any TerminalPTYTransport,
        openingIntent: AirTTYTerminalOpenIntent,
        coalescer: TerminalOutputCoalescer,
        driver: TerminalSessionParserDriver,
        permit: AirTTYTerminalStartPermit,
        onStartResult: (@Sendable (AirTTYTerminalStartResult) async -> Void)? = nil,
        onStartRevoked: (@Sendable () async -> Void)? = nil
    ) async {
        guard !Task.isCancelled else {
            await onStartResult?(.revoked)
            return
        }
        #if DEBUG
        await driver.invokeBeforeTransportStartHookIfSet()
        #endif
        guard !Task.isCancelled else {
            await onStartResult?(.revoked)
            return
        }
        let startResult = await transport.start(openingIntent, permit: permit)
        guard startResult == .started else {
            await onStartRevoked?()
            await onStartResult?(startResult)
            return
        }
        await onStartResult?(.started)
        guard !Task.isCancelled else { return }
        var iterator = transport.events.makeAsyncIterator()
        do {
            while !Task.isCancelled {
                try await coalescer.waitForCapacity()
                guard let event = await iterator.next() else {
                    coalescer.enqueueBarrier { [weak driver] in
                        driver?.handleStreamEOF()
                    }
                    break
                }
                if !permit.whileLive() {
                    if case .ended = event { coalescer.enqueueBarrier { [weak driver] in driver?.handleStreamEOF() } }
                    else { continue }
                    return
                }
                // Update delivered epochs synchronously BEFORE coalescer admission (B1, Structural #4).
                driver.inputGate.observeDeliveredEvent(event)
                switch event {
                case .output(let segment):
                    try await coalescer.enqueueSegmentWithBackpressure(segment)
                case .attached, .outputSize, .streamGap, .replayLegChanged, .replayEnded, .shellReplaced,
                     .routeChanged, .controlChanged, .controlDenied,
                     .reconnecting, .reconnected, .input,
                     .daemonRestarting, .reconnectFailed, .ended:
                    let cost = try event.validatedBufferedByteCost()
                    try await coalescer.enqueueBarrierWithBackpressure(costBytes: cost) { [weak driver] in
                        driver?.handleBarrierEvent(event)
                    }
                }
                if case .ended = event {
                    break
                }
            }
        } catch is CancellationError {
            // Expected on protocol error or deinit teardown.
        } catch {
            // An invalid control payload must not look like an ordinary EOF. Preserve the order
            // of all prior output without retaining the rejected event in the barrier.
            let message = (error as? AirTTYConnError)?.message ?? error.localizedDescription
            coalescer.enqueueBarrier { [weak driver] in
                driver?.triggerProtocolError(message)
            }
        }
    }
}
