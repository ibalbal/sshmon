import Foundation
@testable import SSHMonCore

extension ConnectionContractHarness {
    static let expectedGoldenCount = 121
    static let expectedRootGoldenCount = 76
    static let expectedNullPlaceholderCount = 14
    static let expectedP2GoldenCount = 18

    static var goldenFixtureRegistry: [GoldenFixtureEntry] {
        [
            .object("p2-11/peer.hello.request.json", as: AirTTYPeerHelloRequest.self),
            .object("p2-11/peer.hello.response.json", as: AirTTYControlHello.self),
            .object("p2-11/peer.open.upgradeRequired.json", as: AirTTYPeerUpgradeResponse.self),
            .arrayOfObjects("p2-11/compat-matrix.json", element: AirTTYCompatRow.self),
            .object("p2-11/error.invalidRequest.malformedProtocolHeader.json", as: AirTTYConnError.self),
            .object("p2-11/error.upgradeRequired.app.json", as: AirTTYConnError.self),
            .object("p2-11/error.upgradeRequired.localNetd.json", as: AirTTYConnError.self),
            .object("p2-11/error.upgradeRequired.peerNetd.json", as: AirTTYConnError.self),
            .object("p2-11/hello.response.degraded.json", as: AirTTYControlHello.self),
            .object("p2-11/hello.response.json", as: AirTTYControlHello.self),
            .object("plan.request.json", as: AirTTYTarget.self),
            .object("plan.local.request.json", as: AirTTYTarget.self),
            .object("plan.response.json", as: AirTTYRoutePlan.self),
            .object("ticket.pty.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.exec.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.monitor.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.sftp.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.response.json", as: AirTTYTicketResponse.self),
            .object("stream.request.json", as: AirTTYStreamParameters.self),
            .object("stream.exec.route.json", as: AirTTYRoute.self),
            .object("stream.pty.route.json", as: AirTTYPTYControlMessage.self),
            .object("pty-session-control.json", as: AirTTYPTYControlMessage.self),
            .object("p1-03g/pty-overflow-reset.json", as: AirTTYPTYControlMessage.self),
            .object("p2/ticket.pty.labels.request.json", as: AirTTYTicketRequest.self),
            .object("p2/ticket.pty.resume.observe.request.json", as: AirTTYTicketRequest.self),
            .object("p2/pty-sessions.list.response.json", as: AirTTYPTYSessionList.self),
            .object("p2/pty-sessions.list.peer.response.json", as: AirTTYPTYSessionList.self),
            .object("p2/pty-sessions.patch.request.json", as: AirTTYPTYSessionRename.self),
            .object("p2/pty-sessions.patch.response.json", as: AirTTYPTYSessionInfo.self),
            .object("p2/pty-sessions.delete.error.json", as: AirTTYConnError.self),
            .object("p2/events.ptySession.json", as: AirTTYPTYSessionInfo.self),
            .object("p2/events.ptySessionRemoved.json", as: AirTTYPTYSessionRemoved.self),
            .object("p2/pty.control.session.replay.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.session.lease.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.shellReplaced.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.inputDropped.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.outputGeneration.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.ackShellGeneration.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.replayBoundary.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.frame.close.request.json", as: AirTTYPTYCloseRequestPayload.self),
            .object("p2/pty.control.closeDenied.json", as: AirTTYPTYControlMessage.self),
            .object("q41/pty.error.json", as: AirTTYPTYControlMessage.self),
            .object("q41/exec.exit.json", as: AirTTYExecExitPayload.self),
            .object("q41/exec.timeout.json", as: AirTTYExecExitPayload.self),
            .object("q41/exec.output-limit.json", as: AirTTYExecExitPayload.self),
            .object("q41/exec.error.json", as: AirTTYExecExitPayload.self),
            .object("q41/monitor.error.json", as: AirTTYMonitorFailure.self),
            .object("stream.monitor.route.json", as: AirTTYMonitorRouteMessage.self),
            .object("events.prompt.json", as: AirTTYPrompt.self),
            .object("events.prompt.hostKeyChanged.json", as: AirTTYPrompt.self),
            .object("events.prompt.challenge.json", as: AirTTYPrompt.self),
            .object("events.promptClosed.json", as: AirTTYPromptClosedEvent.self),
            .object("events.route.json", as: AirTTYRouteEvent.self),
            .object("events.state.json", as: AirTTYStateEvent.self),
            .object("events.state.reconnecting.json", as: AirTTYStateEvent.self),
            .object("events.state.closed.json", as: AirTTYStateEvent.self),
            .object("q36/events.state.failed.json", as: AirTTYStateEvent.self),
            .object("q38/events.snapshot.json", as: AirTTYSnapshotBoundary.self),
            .object("q38/events.snapshotEnd.json", as: AirTTYSnapshotBoundary.self),
            .object("q51/daemon-status-event.json", as: AirTTYDaemonStatusEvent.self),
            .object("prompts.request.json", as: AirTTYPromptAnswer.self),
            .object("prompts.challenge.request.json", as: AirTTYPromptAnswer.self),
            .object("prompts.cancel.request.json", as: AirTTYPromptAnswer.self),
            .arrayOfObjects("trust.get.response.json", element: AirTTYTrustEntry.self),
            .object("trust.post.request.json", as: AirTTYTrustAcceptRequest.self),
            .object("trust.delete.request.json", as: AirTTYTrustDeleteRequest.self),
            .object("trust.remove.not-found.response.json", as: AirTTYConnError.self),
            .object("environment.request.json", as: AirTTYEnvironmentRequest.self),
            .object("preferences.get.response.json", as: AirTTYConnectionPreferences.self),
            .object("preferences.get.ios.response.json", as: AirTTYConnectionPreferences.self),
            .object("preferences.put.request.json", as: AirTTYConnectionPreferences.self),
            .object("preferences.put.response.json", as: AirTTYConnectionPreferences.self),
            .object("forwards.status.request.json", as: AirTTYForwardsStatusQuery.self),
            .object("forwards.status.response.json", as: AirTTYForwardsStatusResponse.self),
            .object("forwards.sync.request.json", as: AirTTYForwardsSyncRequest.self),
            .object("forwards.sync.response.json", as: AirTTYForwardsSyncResponse.self),
            .object("forwards.sync.mesh.response.json", as: AirTTYForwardsSyncResponse.self),
            .object("forwards.sync.openssh.response.json", as: AirTTYForwardsSyncResponse.self),
            .object("sessions.close.response.json", as: AirTTYSessionCloseResponse.self),
            .object("servers.evict.response.json", as: AirTTYEvictResponse.self),
            .object("test.request.json", as: AirTTYTestRequest.self),
            .object("test.response.json", as: AirTTYProbeReport.self),
            .object("test.mesh.response.json", as: AirTTYProbeReport.self),
            .object("test.openssh.response.json", as: AirTTYProbeReport.self),
            .object("deploy-key.mesh.response.json", as: AirTTYConnError.self),
            .object("q48/engine-options.request.json", as: AirTTYEngineOptionsRequest.self),
            .object("q48/engine-options.response.json", as: AirTTYEngineOptions.self),
            .object("q48/error.openssh-required.json", as: AirTTYConnError.self),
            .object("q48/error.openssh-unsupported.json", as: AirTTYConnError.self),
            .object("q48/error.mesh-peer.json", as: AirTTYConnError.self),
            .object("keygen.request.json", as: AirTTYKeygenRequest.self),
            .object("keygen.response.json", as: AirTTYGeneratedKeyPair.self),
            .object("deploy-key.request.json", as: AirTTYDeployKeyRequest.self),
            .object("deploy-key.response.json", as: AirTTYDeployKeyResult.self),
            .object("cwd.request.json", as: AirTTYCWDRequest.self),
            .object("cwd.response.json", as: AirTTYCWDResponse.self),
            .object("agents.response.json", as: AirTTYAgentsResponse.self),
            .object("error.response.json", as: AirTTYConnError.self),
            .object("q36/error.response.json", as: AirTTYConnError.self),
            .object("reconnect-policy.json", as: AirTTYReconnectPolicy.self),
            .object("route-info.local.json", as: AirTTYRoute.self),
            .object("route-info.direct.json", as: AirTTYRoute.self),
            .object("route-info.lan.json", as: AirTTYRoute.self),
            .object("route-info.meshDirect.json", as: AirTTYRoute.self),
            .object("route-info.meshDirect.peer.json", as: AirTTYRoute.self),
            .object("route-info.meshRelay.json", as: AirTTYRoute.self),
            .object("route-info.jump.json", as: AirTTYRoute.self),
            .nullPlaceholder("events.request.json"),
            .nullPlaceholder("prompts.response.json"),
            .nullPlaceholder("trust.get.request.json"),
            .nullPlaceholder("trust.post.response.json"),
            .nullPlaceholder("trust.delete.response.json"),
            .nullPlaceholder("trust.remove.request.json"),
            .nullPlaceholder("trust.remove.response.json"),
            .nullPlaceholder("environment.response.json"),
            .nullPlaceholder("preferences.get.request.json"),
            .nullPlaceholder("sessions.close.request.json"),
            .nullPlaceholder("sessions.reconnect.request.json"),
            .nullPlaceholder("sessions.reconnect.response.json"),
            .nullPlaceholder("servers.evict.request.json"),
            .nullPlaceholder("agents.request.json"),
        ]
    }
}

struct AirTTYCompatRow: Codable {
    let name: String
    let local: AirTTYProtocolHandshake
    let remote: AirTTYProtocolHandshake
    let result: AirTTYCompatResult
}

private struct AirTTYPeerHelloRequest: Codable {
    let kind: String
    let controlProtocol: String
}

private struct AirTTYPeerUpgradeResponse: Codable {
    let ok: Bool
    let error: String
    let errorCode: AirTTYConnectionErrorCode
    let upgrade: AirTTYUpgrade
}
