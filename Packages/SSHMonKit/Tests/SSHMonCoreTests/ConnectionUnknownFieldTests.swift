import Foundation
import XCTest
@testable import SSHMonCore

final class ConnectionUnknownFieldTests: XCTestCase {
    // MARK: - Top-Level Unknown Field Rejection Across All Typed Golden Fixtures

    func testAllTypedGoldenFixturesRejectTopLevelUnknownFields() throws {
        let typedEntries = ConnectionContractHarness.goldenFixtureRegistry.filter { !$0.isNullPlaceholder }
        XCTAssertEqual(
            typedEntries.count,
            ConnectionContractHarness.expectedGoldenCount - ConnectionContractHarness.expectedNullPlaceholderCount
        )
        XCTAssertEqual(typedEntries.count, 162)
        XCTAssertEqual(typedEntries.filter { !$0.filename.contains("/") }.count, 63)

        for entry in typedEntries {
            let data = try ConnectionContractHarness.loadContractFixture(named: entry.filename)
            entry.verifyUnknownField(data, #filePath, #line)
        }

        // Also assert every element (0...3) of the array fixture `trust.get.response.json` rejects unknown fields.
        let trustData = try ConnectionContractHarness.loadContractFixture(named: "trust.get.response.json")
        guard case let .array(items) = try ContractJSONValue.parse(trustData) else {
            return XCTFail("Expected JSON array in trust.get.response.json")
        }
        XCTAssertEqual(items.count, 4, "Expected 4 entries in trust.get.response.json")
        for index in 0..<4 {
            ConnectionContractHarness.assertRejectsUnknownField(
                [AirTTYTrustEntry].self,
                in: trustData,
                at: ["\(index)"]
            )
        }
    }

    // MARK: - Nested Unknown Field Rejection on Real Golden Fixtures

    func testGoldenFixturesRejectNestedUnknownFields() throws {
        try assertRejectsNested(AirTTYConnectionTarget.self, fixture: "plan.request.json", paths: [["jumpChain", "0"], ["externalKeys", "0"], ["inlineIdentity"]])
        try assertRejectsNested(AirTTYTicketRequest.self, fixture: "p2-09/ticket.pty.request.json", paths: [["target"], ["pty"]])
        try assertRejectsNested(AirTTYCredentialPrompt.self, fixture: "p2-09/events.prompt.credential.json", paths: [["endpoint"]])
        try assertRejectsNested(AirTTYAuthResult.self, fixture: "p2-09/events.authResult.json", paths: [["endpoints", "0"]])
        try assertRejectsNested(
            AirTTYConnectionTarget.self,
            fixture: "p2-09/target.inlineIdentity.json",
            paths: [["inlineIdentity"], ["jumpChain", "0"], ["jumpChain", "1", "inlineIdentity"]]
        )
        try assertRejectsNested(AirTTYRoutePlan.self, fixture: "plan.response.json", paths: [["target"], ["candidates", "0"]])
        try assertRejectsNested(AirTTYTicketRequest.self, fixture: "ticket.pty.request.json", paths: [["target"], ["pty"], ["pty", "resume"]])
        try assertRejectsNested(AirTTYTicketRequest.self, fixture: "p2/ticket.pty.resume.observe.request.json", paths: [["target"], ["pty"], ["pty", "resume"]])
        try assertRejectsNested(AirTTYTicketRequest.self, fixture: "ticket.exec.request.json", paths: [["target"], ["exec"]])
        try assertRejectsNested(AirTTYTicketRequest.self, fixture: "ticket.monitor.request.json", paths: [["monitor"]])
        try assertRejectsNested(AirTTYTicketResponse.self, fixture: "ticket.response.json", paths: [["plan"], ["plan", "candidates", "0"]])
        try assertRejectsNested(AirTTYRouteEvent.self, fixture: "events.route.json", paths: [["route"]])
        try assertProductionRejectsNested(AirTTYStateEvent.self, fixture: "events.state.json", paths: [["error"]])
        try assertProductionRejectsNested(AirTTYStateEvent.self, fixture: "events.state.reconnecting.json", paths: [["error"]])
        try assertProductionRejectsNested(AirTTYStateEvent.self, fixture: "q36/events.state.failed.json", paths: [["error"], ["error", "detail"]])
        try assertProductionRejectsNested(AirTTYConnError.self, fixture: "q36/error.response.json", paths: [["detail"]])
        try assertProductionRejectsNested(AirTTYConnError.self, fixture: "p2-11/error.upgradeRequired.app.json", paths: [["upgrade"]])
        try assertRejectsNested(AirTTYPrompt.self, fixture: "events.prompt.json", paths: [["signRequest"]])
        try assertRejectsNested(AirTTYPrompt.self, fixture: "p2-09/prompt.externalSign.cert.json", paths: [["signRequest"]])
        try assertRejectsNested(AirTTYPrompt.self, fixture: "events.prompt.challenge.json", paths: [["questions", "0"]])
        try assertRejectsNested(AirTTYForwardsSyncRequest.self, fixture: "forwards.sync.request.json", paths: [["target"], ["rules", "0"]])
        try assertRejectsNested(AirTTYForwardsSyncResponse.self, fixture: "forwards.sync.response.json", paths: [["statuses", "0"]])
        try assertRejectsNested(AirTTYForwardsStatusResponse.self, fixture: "forwards.status.response.json", paths: [["statuses", "0"]])
        try assertRejectsNested(AirTTYTestRequest.self, fixture: "test.request.json", paths: [["target"]])
        try assertRejectsNested(AirTTYProbeReport.self, fixture: "test.response.json", paths: [["stages", "0"]])
        try assertRejectsNested(AirTTYEngineOptionsRequest.self, fixture: "q48/engine-options.request.json", paths: [["target"]])
        try assertRejectsNested(AirTTYEngineOptions.self, fixture: "q48/engine-options.response.json", paths: [["auto"], ["sshcore"], ["openssh"]])
        try assertRejectsNested(AirTTYDeployKeyRequest.self, fixture: "deploy-key.request.json", paths: [["target"]])
        try assertRejectsNested(AirTTYAgentsResponse.self, fixture: "agents.response.json", paths: [["agents", "0"]])
        try assertRejectsNested(AirTTYPTYControlMessage.self, fixture: "stream.pty.route.json", paths: [["route"]])
        try assertRejectsNested(AirTTYPTYControlMessage.self, fixture: "pty-session-control.json", paths: [["control"]])
        try assertRejectsNested(AirTTYPTYControlMessage.self, fixture: "p2/pty.control.session.replay.json", paths: [["control"]])
        try assertRejectsNested(AirTTYPTYControlMessage.self, fixture: "p2/pty.control.session.lease.json", paths: [["control"]])
        try assertRejectsNested(AirTTYPTYControlMessage.self, fixture: "p2/pty.control.replayBoundary.json", paths: [["control"]])
        try assertRejectsNested(AirTTYMonitorRouteMessage.self, fixture: "stream.monitor.route.json", paths: [["route"]])
        try assertProductionRejectsNested(AirTTYPTYControlMessage.self, fixture: "q41/pty.error.json", paths: [["error"], ["error", "detail"]])
        try assertProductionRejectsNested(AirTTYExecExitPayload.self, fixture: "q41/exec.timeout.json", paths: [["error"]])
        try assertProductionRejectsNested(AirTTYMonitorFailure.self, fixture: "q41/monitor.error.json", paths: [["error"], ["error", "detail"]])

        // ACC nested unknown field rejection via production JSONDecoder (including AirTTYConnError & upgrade envelopes).
        for accErrorFixture in [
            "acc/error.totpRequired.json",
            "acc/error.authorizationUnavailable.json",
            "acc/error.devicePendingApproval.json",
        ] {
            let errData = try ConnectionContractHarness.loadContractFixture(named: accErrorFixture)
            GoldenFixtureEntry.assertProductionDecoderRejectsUnknownField(AirTTYConnError.self, in: errData, at: [])
        }
        let upgradeDeniedAccess = Data(#"{"status":"denied","requestId":"ar-550e8400-e29b-41d4-a716-446655440001","errorCode":"upgradeRequired","error":"upgrade peer","upgrade":{"target":"peerNetd","requiredVersion":"2.0"}}"#.utf8)
        GoldenFixtureEntry.assertProductionDecoderRejectsUnknownField(AccessResponse.self, in: upgradeDeniedAccess, at: ["upgrade"])
        let upgradeStreamResp = Data(#"{"ok":false,"errorCode":"upgradeRequired","error":"upgrade peer","upgrade":{"target":"peerNetd","requiredVersion":"2.0"}}"#.utf8)
        GoldenFixtureEntry.assertProductionDecoderRejectsUnknownField(ACCStreamOpenResponse.self, in: upgradeStreamResp, at: ["upgrade"])

        try assertProductionRejectsNested(
            MembershipStoreSnapshot.self,
            fixture: "acc/membership-store-snapshot.json",
            paths: [["desiredOnline"], ["desiredOnline", "principal"], ["identities", "0"], ["identities", "0", "principal"], ["pendingOps", "0"]]
        )
        try assertProductionRejectsNested(
            AuthSnapshot.self,
            fixture: "acc/auth-snapshot.json",
            paths: [["peers", "0"], ["peers", "0", "principal"], ["grants", "0"], ["grants", "0", "granteePrincipal"], ["grants", "0", "resource"]]
        )
        try assertProductionRejectsNested(
            AccessRequest.self,
            fixture: "acc/access-request.request.json",
            paths: [["subject"], ["resource"], ["targets"]]
        )
        try assertProductionRejectsNested(
            ACCStreamOpenRequest.self,
            fixture: "acc/stream-open.peer-pty.create.request.json",
            paths: [["remoteTerminalOptions"]]
        )
        try assertProductionRejectsNested(
            CoordinatorErrorResponse.self,
            fixture: "acc/coordinator-error.upgrade-required.json",
            paths: [["upgrade"]]
        )
    }

    // MARK: - Removed Legacy Contract Fields

    func testRemovedLegacyFieldsRejectedOnGoldenFixtures() throws {
        let legacyJump: [String: Any] = [
            "host": "192.0.2.5",
            "port": 22,
            "username": "ops",
            "authMethod": "key",
        ]
        let legacyTargetFields: [(String, Any)] = [
            ("jump", legacyJump),
            ("peerRoute", "meshDirect"),
            ("peerRoute", NSNull()),
            ("bypassTUN", true),
            ("poolLane", "interactive"),
            ("meshControlSocket", "/tmp/airtty-mesh.sock"),
            ("knownHostsPath", "/tmp/known_hosts"),
            ("password", "legacy-secret"),
            ("privateKeyPEM", "legacy-pem"),
            ("passphrase", "legacy-passphrase"),
            ("certificatePEM", "legacy-cert"),
        ]
        for filename in ["plan.request.json", "plan.local.request.json"] {
            let data = try ConnectionContractHarness.loadContractFixture(named: filename)
            for (field, value) in legacyTargetFields {
                ConnectionContractHarness.assertRejectsUnknownField(
                    AirTTYConnectionTarget.self,
                    in: data,
                    key: field,
                    value: value
                )
            }
        }
        let planReqData = try ConnectionContractHarness.loadContractFixture(named: "plan.request.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYConnectionTarget.self,
            in: planReqData,
            key: "certificate",
            value: "legacy-ext-cert",
            at: ["externalKeys", "0"]
        )
        for hopSecret in ["password", "privateKeyPEM", "passphrase", "certificatePEM"] {
            ConnectionContractHarness.assertRejectsUnknownField(
                AirTTYConnectionTarget.self,
                in: planReqData,
                key: hopSecret,
                value: "legacy-hop-secret",
                at: ["jumpChain", "0"]
            )
        }

        let planResponseData = try ConnectionContractHarness.loadContractFixture(named: "plan.response.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYRoutePlan.self,
            in: planResponseData,
            key: "peerRoute",
            value: "direct",
            at: ["target"]
        )
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYRoutePlan.self,
            in: planResponseData,
            key: "peerRoute",
            value: NSNull(),
            at: ["target"]
        )

        let trustData = try ConnectionContractHarness.loadContractFixture(named: "trust.get.response.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            [AirTTYTrustEntry].self,
            in: trustData,
            key: "fingerprint",
            value: "SHA256:legacyFingerprint",
            at: ["0"]
        )

        let policyData = try ConnectionContractHarness.loadContractFixture(named: "reconnect-policy.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYReconnectPolicy.self,
            in: policyData,
            key: "backoff",
            value: [1, 2, 4]
        )
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYReconnectPolicy.self,
            in: policyData,
            key: "stableResetAfter",
            value: "30s"
        )

        // §8 Q12: `/v1/conn/cwd` migrated from `serverId` to `sessionId`.
        let cwdReqData = try ConnectionContractHarness.loadContractFixture(named: "cwd.request.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYCWDRequest.self,
            in: cwdReqData,
            key: "serverId",
            value: "airtty-legacy"
        )
        let cwdRespData = try ConnectionContractHarness.loadContractFixture(named: "cwd.response.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYCWDResponse.self,
            in: cwdRespData,
            key: "serverId",
            value: "airtty-legacy"
        )

        let legacyConnection: [String: Any] = ["host": "198.51.100.10", "port": 22]

        let testReqData = try ConnectionContractHarness.loadContractFixture(named: "test.request.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYTestRequest.self,
            in: testReqData,
            key: "connection",
            value: legacyConnection
        )
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYTestRequest.self,
            in: testReqData,
            key: "promptSessionId",
            value: "legacy-prompt-session"
        )

        let deployKeyReqData = try ConnectionContractHarness.loadContractFixture(named: "deploy-key.request.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYDeployKeyRequest.self,
            in: deployKeyReqData,
            key: "connection",
            value: legacyConnection
        )
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYDeployKeyRequest.self,
            in: deployKeyReqData,
            key: "promptSessionId",
            value: "legacy-prompt-session"
        )
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYDeployKeyRequest.self,
            in: deployKeyReqData,
            key: "publicKeyLine",
            value: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestLegacyKey"
        )

        let forwardsSyncReqData = try ConnectionContractHarness.loadContractFixture(named: "forwards.sync.request.json")
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYForwardsSyncRequest.self,
            in: forwardsSyncReqData,
            key: "connection",
            value: legacyConnection
        )
        ConnectionContractHarness.assertRejectsUnknownField(
            AirTTYForwardsSyncRequest.self,
            in: forwardsSyncReqData,
            key: "promptSessionId",
            value: "legacy-prompt-session"
        )
    }

    // MARK: - StrictJSONSchema Unit Check

    func testStrictJSONSchemaValidatorCatchesNestedUnknownKeys() throws {
        let schema = StrictJSONSchema.object(
            allowedKeys: ["meta", "items", "freeform"],
            properties: [
                "meta": .object(allowedKeys: ["host"]),
                "items": .array(element: .object(allowedKeys: ["id"])),
                "freeform": .any,
            ]
        )

        let valid = try ContractJSONValue.parse(
            Data(#"{"meta":{"host":"203.0.113.10"},"items":[{"id":"a"}],"freeform":{"nested":true}}"#.utf8)
        )
        XCTAssertEqual(schema.collectUnknownKeys(in: valid), [])
        XCTAssertNoThrow(try schema.validate(valid))

        let invalid = try ContractJSONValue.parse(
            Data(
                #"{"extraRoot":1,"meta":{"host":"203.0.113.10","extraMeta":"x"},"items":[{"id":"a"},{"id":"b","rogue":true}],"freeform":{"ignored":2}}"#
                    .utf8
            )
        )
        let expected = ["$.extraRoot", "$.items[1].rogue", "$.meta.extraMeta"]
        XCTAssertEqual(schema.collectUnknownKeys(in: invalid), expected)
        XCTAssertThrowsError(try schema.validate(invalid)) { error in
            XCTAssertEqual(error as? ContractValidationError, .unknownKeys(expected))
        }

        // Verify `strictDecode` enforces an optional `StrictJSONSchema` alongside re-encode diffing.
        let restrictivePolicySchema = StrictJSONSchema.object(allowedKeys: ["backoffSeconds"])
        let policyData = Data(#"{"backoffSeconds":[1,2],"stableResetSeconds":30}"#.utf8)
        XCTAssertThrowsError(
            try ConnectionContractHarness.strictDecode(
                AirTTYReconnectPolicy.self,
                from: policyData,
                schema: restrictivePolicySchema
            )
        ) { error in
            XCTAssertEqual(error as? ContractValidationError, .unknownKeys(["$.stableResetSeconds"]))
        }
    }

    // MARK: - Private Helpers

    private func assertRejectsNested<T: Codable>(
        _ type: T.Type,
        fixture filename: String,
        paths: [[String]],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let data = try ConnectionContractHarness.loadContractFixture(named: filename)
        for path in paths {
            ConnectionContractHarness.assertRejectsUnknownField(
                type,
                in: data,
                at: path,
                file: file,
                line: line
            )
        }
    }

    private func assertProductionRejectsNested<T: Decodable>(
        _ type: T.Type,
        fixture filename: String,
        paths: [[String]],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let data = try ConnectionContractHarness.loadContractFixture(named: filename)
        for path in paths {
            GoldenFixtureEntry.assertProductionDecoderRejectsUnknownField(
                type,
                in: data,
                at: path,
                file: file,
                line: line
            )
        }
    }
}
