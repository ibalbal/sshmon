import Foundation
import XCTest
@testable import SSHMonCore

extension ConnectionContractHarness {
    static let expectedGoldenCount = 177
    static let expectedRootGoldenCount = 78
    static let expectedNullPlaceholderCount = 15
    static let expectedP2GoldenCount = 20
    static let expectedP209GoldenCount = 25
    static let expectedACCGoldenCount = 27
    static var goldenFixtureRegistry: [GoldenFixtureEntry] {
        [
            .strictObject("acc/access-request.cancel.json", as: AccessRequest.self),
            .strictObject("acc/access-request.request.json", as: AccessRequest.self),
            .strictObject("acc/access-request.wait.json", as: AccessRequest.self),
            .strictObject("acc/access-response.allowed.json", as: AccessResponse.self),
            .strictObject("acc/access-response.denied.json", as: AccessResponse.self),
            .strictObject("acc/access-response.pending.json", as: AccessResponse.self),
            .strictObject("acc/approval-delivery.json", as: ApprovalDelivery.self),
            .strictObject("acc/auth-snapshot.json", as: AuthSnapshot.self),
            .strictObject("acc/conn-scope-key.local.json", as: ConnScopeKey.self),
            .strictObject("acc/conn-scope-key.mesh.json", as: ConnScopeKey.self),
            .strictObject("acc/coordinator-error.two-factor-required.json", as: CoordinatorErrorResponse.self),
            .strictObject("acc/coordinator-error.upgrade-required.json", as: CoordinatorErrorResponse.self),
            .strictObject("acc/coordinator-hello.response.json", as: CoordinatorHello.self),
            .strictObject("acc/egress-decision.json", as: DialEgressDecision.self),
            .strictArrayOfObjects("acc/error-codes.matrix.json", element: ACCErrorSpec.self),
            .strictObject("acc/error.authorizationUnavailable.json", as: AirTTYConnError.self),
            .strictObject("acc/error.devicePendingApproval.json", as: AirTTYConnError.self),
            .strictObject("acc/error.totpRequired.json", as: AirTTYConnError.self),
            .strictObject("acc/membership-store-snapshot.json", as: MembershipStoreSnapshot.self),
            .strictObject("acc/recovery-device-proof.json", as: RecoveryDeviceProof.self),
            .strictObject("acc/remote-terminal-options.json", as: RemoteTerminalOptions.self),
            .strictObject("acc/removal-confirm.request.json", as: RemovalConfirmRequest.self),
            .strictObject("acc/removal-plan.json", as: RemovalPlan.self),
            .strictObject("acc/stream-open.access-limit-reached.response.json", as: ACCStreamOpenResponse.self),
            .strictObject("acc/stream-open.peer-pty.create.request.json", as: ACCStreamOpenRequest.self),
            .strictObject("acc/stream-open.peer-pty.observe.request.json", as: ACCStreamOpenRequest.self),
            .strictObject("acc/stream-open.peer-pty.observe.response.json", as: ACCStreamOpenResponse.self),
            .strictObject("p2-09/error.authRequired.configChanged.json", as: AirTTYConnError.self),
            .strictObject("p2-09/error.authRequired.credentialsRequired.json", as: AirTTYConnError.self),
            .strictObject("p2-09/error.authRequired.transportUnavailable.json", as: AirTTYConnError.self),
            .strictObject("p2-09/error.invalidRequest.credentialRevision.json", as: AirTTYConnError.self),
            .strictObject("p2-09/error.invalidRequest.credentialsNotAllowed.json", as: AirTTYConnError.self),
            .object("p2-09/events.authResult.json", as: AirTTYAuthResult.self),
            .object("p2-09/events.prompt.credential.json", as: AirTTYCredentialPrompt.self),
            .object("p2-09/hello.response.providerMissing.json", as: AirTTYControlHello.self),
            .object("p2-09/prompt.externalSign.cert.json", as: AirTTYPrompt.self),
            .credentialAnswer("available.certificatePEM", .available([.certificatePEM("fixture-only")])),
            .credentialAnswer("available.externalKeyCertificates", .available([.externalKeyCertificates(["key-ref": "fixture-only"])])),
            .credentialAnswer("available.passphrase", .available([.passphrase("fixture-only")])),
            .credentialAnswer("available.privateKey", .available([.privateKey("fixture-only")])),
            .credentialAnswer("available", .available([.password("fixture-only")])),
            .credentialAnswer("cancelled", .cancelled),
            .credentialAnswer("missing", .missing),
            .credentialAnswer("stale", .stale),
            .credentialAnswer("unavailable", .unavailable),
            .object("p2-09/target.certificateFingerprint.json", as: AirTTYConnectionTarget.self),
            .object("p2-09/target.credentialRevision.json", as: AirTTYConnectionTarget.self),
            .object("p2-09/target.inlineIdentity.json", as: AirTTYConnectionTarget.self),
            .object("p2-09/ticket.credentialRevision.invalid.request.json", as: AirTTYTicketRequest.self),
            .object("p2-09/ticket.credentialRevision.missingHop.request.json", as: AirTTYTicketRequest.self),
            .object("p2-09/ticket.pty.request.json", as: AirTTYTicketRequest.self),
            .object("p2-09/ticket.sftp.request.json", as: AirTTYTicketRequest.self),
            .object("p2-11/peer.hello.request.json", as: AirTTYPeerHelloRequest.self),
            .object("p2-11/peer.hello.response.json", as: AirTTYControlHello.self),
            .object("p2-11/peer.open.upgradeRequired.json", as: AirTTYPeerUpgradeResponse.self),
            .arrayOfObjects("p2-11/compat-matrix.json", element: AirTTYCompatRow.self),
            .strictObject("p2-11/error.invalidRequest.malformedProtocolHeader.json", as: AirTTYConnError.self),
            .strictObject("p2-11/error.upgradeRequired.app.json", as: AirTTYConnError.self),
            .strictObject("p2-11/error.upgradeRequired.localNetd.json", as: AirTTYConnError.self),
            .strictObject("p2-11/error.upgradeRequired.peerNetd.json", as: AirTTYConnError.self),
            .object("p2-11/hello.response.degraded.json", as: AirTTYControlHello.self),
            .object("p2-11/hello.response.json", as: AirTTYControlHello.self),
            .object("plan.request.json", as: AirTTYConnectionTarget.self),
            .object("plan.local.request.json", as: AirTTYConnectionTarget.self),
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
            .strictObject("p2/pty-sessions.delete.error.json", as: AirTTYConnError.self),
            .strictObject("p2/pty-resume.terminated.error.json", as: AirTTYConnError.self),
            .object("p2/events.ptySession.json", as: AirTTYPTYSessionInfo.self),
            .object("p2/events.ptySessionRemoved.json", as: AirTTYPTYSessionRemoved.self),
            .object("p2/pty.control.session.replay.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.session.lease.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.shellReplaced.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.inputDropped.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.outputGeneration.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.outputSize.json", as: AirTTYPTYControlMessage.self),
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
            .strictObject("trust.remove.not-found.response.json", as: AirTTYConnError.self),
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
            .object("servers.retire.request.json", as: AirTTYRetireRequest.self),
            .object("test.request.json", as: AirTTYTestRequest.self),
            .object("test.response.json", as: AirTTYProbeReport.self),
            .object("test.mesh.response.json", as: AirTTYProbeReport.self),
            .object("test.openssh.response.json", as: AirTTYProbeReport.self),
            .strictObject("deploy-key.mesh.response.json", as: AirTTYConnError.self),
            .object("q48/engine-options.request.json", as: AirTTYEngineOptionsRequest.self),
            .object("q48/engine-options.response.json", as: AirTTYEngineOptions.self),
            .strictObject("q48/error.openssh-required.json", as: AirTTYConnError.self),
            .strictObject("q48/error.openssh-unsupported.json", as: AirTTYConnError.self),
            .strictObject("q48/error.mesh-peer.json", as: AirTTYConnError.self),
            .object("keygen.request.json", as: AirTTYKeygenRequest.self),
            .object("keygen.response.json", as: AirTTYGeneratedKeyPair.self),
            .object("deploy-key.request.json", as: AirTTYDeployKeyRequest.self),
            .object("deploy-key.response.json", as: AirTTYDeployKeyResult.self),
            .object("cwd.request.json", as: AirTTYCWDRequest.self),
            .object("cwd.response.json", as: AirTTYCWDResponse.self),
            .object("agents.response.json", as: AirTTYAgentsResponse.self),
            .strictObject("error.response.json", as: AirTTYConnError.self),
            .strictObject("q36/error.response.json", as: AirTTYConnError.self),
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
            .nullPlaceholder("servers.retire.response.json"),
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

extension GoldenFixtureEntry {
    /// Registers an ACC wire type whose production `init(from:)` strictly rejects unknown JSON keys.
    static func strictObject<T: Codable>(_ filename: String, as type: T.Type) -> GoldenFixtureEntry {
        GoldenFixtureEntry(
            filename: filename,
            isNullPlaceholder: false,
            verifyRoundTrip: { data, file, line in
                do {
                    _ = try ConnectionContractHarness.assertStrictRoundTrip(type, data: data, file: file, line: line)
                } catch {
                    XCTFail("[\(filename)] strict round-trip failed: \(error)", file: file, line: line)
                    throw error
                }
            },
            verifyUnknownField: { data, file, line in
                assertProductionDecoderRejectsUnknownField(type, in: data, at: [], file: file, line: line)
            }
        )
    }

    static func strictArrayOfObjects<T: Codable>(_ filename: String, element: T.Type) -> GoldenFixtureEntry {
        GoldenFixtureEntry(
            filename: filename,
            isNullPlaceholder: false,
            verifyRoundTrip: { data, file, line in
                do {
                    _ = try ConnectionContractHarness.assertStrictRoundTrip([T].self, data: data, file: file, line: line)
                } catch {
                    XCTFail("[\(filename)] strict array round-trip failed: \(error)", file: file, line: line)
                    throw error
                }
            },
            verifyUnknownField: { data, file, line in
                assertProductionDecoderRejectsUnknownField([T].self, in: data, at: ["0"], file: file, line: line)
            }
        )
    }

    static func assertProductionDecoderRejectsUnknownField<T: Decodable>(
        _ type: T.Type,
        in data: Data,
        key: String = "__unknownContractField__",
        value: Any = "unexpected",
        at path: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        do {
            let root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let mutated = try injectUnknownKey(into: root, path: path[...], key: key, value: value)
            let mutatedData = try JSONSerialization.data(withJSONObject: mutated, options: [.fragmentsAllowed])
            XCTAssertThrowsError(
                try AirTTYConnectionJSON.makeDecoder().decode(type, from: mutatedData),
                "Expected production JSONDecoder to reject unknown key \(key) at \(path)",
                file: file,
                line: line
            )
        } catch {
            XCTFail("Failed to inject unknown key \(key) at \(path): \(error)", file: file, line: line)
        }
    }

    private static func injectUnknownKey(
        into node: Any,
        path: ArraySlice<String>,
        key: String,
        value: Any
    ) throws -> Any {
        guard let segment = path.first else {
            guard var dict = node as? [String: Any] else {
                throw ContractValidationError.invalidInjectionPath("$")
            }
            dict[key] = value
            return dict
        }
        let rest = path.dropFirst()
        if var dict = node as? [String: Any], let child = dict[segment] {
            dict[segment] = try injectUnknownKey(into: child, path: rest, key: key, value: value)
            return dict
        }
        if var array = node as? [Any], let index = Int(segment), array.indices.contains(index) {
            array[index] = try injectUnknownKey(into: array[index], path: rest, key: key, value: value)
            return array
        }
        throw ContractValidationError.invalidInjectionPath(segment)
    }
}
