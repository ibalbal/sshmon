import Foundation

extension TerminalSessionTransportWriter {
    // MARK: - Single Serial Transport Event Consumer (Off-MainActor)

    static func runEventReader(
        transport: any TerminalPTYTransport,
        openingIntent: AirTTYTerminalOpenIntent,
        coalescer: TerminalOutputCoalescer,
        driver: TerminalSessionParserDriver,
        permit: AirTTYTerminalStartPermit,
        onStartRevoked: (@Sendable () async -> Void)? = nil
    ) async {
        guard !Task.isCancelled else { return }
        #if DEBUG
        await driver.invokeBeforeTransportStartHookIfSet()
        #endif
        guard !Task.isCancelled else { return }
        guard await transport.start(openingIntent, permit: permit) == .started else {
            await onStartRevoked?()
            return
        }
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
                if driver.observeDeliveredEvent(event) {
                    driver.writer.purgeStalePending()
                }
                // The first attachment purges unbound pre-start input with a discard notice.
                if case .attached = event { driver.writer.writes.handleDidAttach() }
                switch event {
                case .output(let segment):
                    try await coalescer.enqueueSegmentWithBackpressure(segment)
                case .attached, .streamGap, .replayEnded, .shellReplaced,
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
