import Foundation

/// The session owns a single event consumer. Reattachment remains in the transport.
public protocol TerminalPTYTransport: AnyObject, Sendable {
    var events: AsyncStream<AirTTYTerminalEvent> { get }
    func start(_ intent: AirTTYTerminalOpenIntent) async
    func write(_ data: Data) async
    func writeImmediately(_ data: Data, forSessionID sessionID: String) async throws -> Bool
    func resize(_ size: TerminalSize) async
    func reconnectNow() async
    func detach() async
    func close() async
}

extension AirTTYTerminalAttachment: TerminalPTYTransport {}
