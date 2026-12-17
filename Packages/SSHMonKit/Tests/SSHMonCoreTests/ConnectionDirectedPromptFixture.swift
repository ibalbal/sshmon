import Foundation
@testable import SSHMonCore

/// Simulates an active request while the attachment exercises its separate input and presentation state.
func registerTestPromptSource(
    _ client: ConnectionClient, epoch: String, sessionID: String,
    owner: UUID? = nil, source: AirTTYPromptPresenter.Source = .foreground
) async throws {
    let request = AirTTYProviderRequest(
        epoch: epoch, target: connectionTestTarget, snapshot: .standalone(for: connectionTestTarget),
        context: .init(source: source, owner: owner), interactive: true,
        isCurrent: { true }, read: { _, _ in .missing }, accepted: { _, _ in }
    )
    try await client.events.registerProviderRequest("request-\(sessionID)", request: request)
}

extension ConnectionScriptRequest {
    func sendDirectedPrompt(_ data: Data, closed: Bool = false) async throws {
        var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard let sessionID = fields["sessionId"] as? String else { throw ConnectionTestFailure.request("Missing prompt session ID") }
        if !closed {
            fields["serverId"] = connectionTestTarget.serverID
            fields["requestIds"] = ["request-\(sessionID)"]
            fields["flightId"] = "flight-\(sessionID)"
            fields["attemptId"] = "attempt-\(sessionID)"
        }
        let body = try JSONSerialization.data(withJSONObject: fields)
        let event = closed ? "promptClosed" : "prompt"
        try await write(ConnectionScriptReply.chunk(Data("event: \(event)\ndata: ".utf8) + body + Data("\n\n".utf8)))
    }
}
