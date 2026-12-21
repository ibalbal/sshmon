import Foundation

/// The session owns a single event consumer. Reattachment remains in the transport.
public protocol TerminalPTYTransport: AnyObject, Sendable {
    var events: AsyncStream<AirTTYTerminalEvent> { get }
    @discardableResult
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult
    func write(_ data: Data, token: TerminalWriteToken) async
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, size: TerminalSize) async throws -> Bool
    func resize(_ size: TerminalSize) async
    func reconnectNow() async
    func detach() async
    func close() async
}

extension AirTTYTerminalAttachment: TerminalPTYTransport {}

/// Bound to the delivered handle, even when a replacement reuses the shell number.
public struct TerminalWriteToken: Sendable {
    let handleID: String?
    public let generation: UInt64?
    let isCurrent: @Sendable () -> Bool
}

/// Capture on the submitting thread, before any platform FIFO or async hop.
public final class TerminalSessionInputAdmission: Sendable {
    private let gate = TerminalSessionInputGate()

    public init() {}

    public func observe(_ event: AirTTYTerminalEvent) {
        gate.observeDeliveredEvent(event)
        gate.observeParsedEvent(event)
    }

    public func admit(_ data: Data, forSessionID sessionID: String? = nil) -> TerminalAdmittedInput? {
        let kind: WriteAdmission.Kind = sessionID == nil ? .user : .reply(generation: nil)
        guard let admission = gate.captureParsed(kind),
              sessionID == admission.immediateSessionID else { return nil }
        return TerminalAdmittedInput(data: data, sessionID: sessionID, token: gate.token(for: admission))
    }
}

public struct TerminalAdmittedInput: Sendable {
    let data: Data
    let sessionID: String?
    let token: TerminalWriteToken

    /// Only immediate writes have a synchronous delivery verdict.
    @discardableResult
    public func submit(to transport: any TerminalPTYTransport) async throws -> Bool {
        if let sessionID {
            return try await transport.writeImmediately(data, forSessionID: sessionID, token: token)
        }
        await transport.write(data, token: token)
        return false
    }
}
