import Foundation

/// The session owns a single event consumer. Reattachment remains in the transport.
public protocol TerminalPTYTransport: AnyObject, Sendable {
    var events: AsyncStream<AirTTYTerminalEvent> { get }
    @discardableResult
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult
    func write(_ data: Data, token: TerminalWriteToken) async
    func writeImmediately(_ data: Data, forSessionID sessionID: String, token: TerminalWriteToken) async throws -> Bool
    func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64,
        expectedArbitrationEpoch: UInt64,
        size: TerminalSize,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool
    func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64,
        expectedArbitrationEpoch: UInt64,
        size: TerminalSize,
        requireUncontrolled: Bool,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool
    func reconnectNow() async
    func detach() async
    func close() async
}

public extension TerminalPTYTransport {
    func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64,
        expectedArbitrationEpoch: UInt64,
        size: TerminalSize,
        requireUncontrolled: Bool,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool {
        try await claimControl(
            forSessionID: sessionID,
            expectedGeneration: expectedGeneration,
            expectedReplayLeg: expectedReplayLeg,
            expectedArbitrationEpoch: expectedArbitrationEpoch,
            size: size,
            isCurrent: isCurrent
        )
    }
}

extension AirTTYTerminalAttachment: TerminalPTYTransport {}

/// Bound to the delivered handle, replay leg, generation, and optional controller arbitration epoch.
public struct TerminalWriteToken: Sendable {
    let handleID: String?
    public let generation: UInt64?
    public let replayLeg: UInt64
    public let requiredControllerArbitrationEpoch: UInt64?
    public let isCurrent: @Sendable () -> Bool

    init(
        handleID: String?,
        generation: UInt64?,
        replayLeg: UInt64 = 0,
        requiredControllerArbitrationEpoch: UInt64? = nil,
        isCurrent: @escaping @Sendable () -> Bool
    ) {
        self.handleID = handleID
        self.generation = generation
        self.replayLeg = replayLeg
        self.requiredControllerArbitrationEpoch = requiredControllerArbitrationEpoch
        self.isCurrent = isCurrent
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
