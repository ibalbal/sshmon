import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionCredentialSplitTests: XCTestCase {
    private static let forbiddenCredentialKeys: Set<String> = [
        "password",
        "privatekeypem",
        "privatekey",
        "passphrase",
        "certificatepem",
        "certificate",
        "externalkeycertificates",
        "credentials",
        "secret",
    ]

    private static let sampleDate = Date(timeIntervalSince1970: 1_796_688_000)
    private static let validEd25519Pub =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"

    private static let canaries = [
        "CANARY_TARGET_PASSWORD_P209",
        "CANARY_TARGET_PRIVATE_KEY_P209",
        "CANARY_TARGET_PASSPHRASE_P209",
        "CANARY_TARGET_CERTIFICATE_P209",
        "CANARY_EXTERNAL_KEY_CERT_P209",
        "CANARY_HOP1_PASSWORD_P209",
        "CANARY_HOP2_PRIVATE_KEY_P209",
    ]

    private func makeCanaryCredentials() -> AirTTYEndpointCredentials {
        AirTTYEndpointCredentials(
            password: Self.canaries[0], privateKeyPEM: Self.canaries[1], passphrase: Self.canaries[2],
            certificatePEM: Self.canaries[3], externalKeyCertificates: ["se://identity/test": Self.canaries[4]]
        )
    }

    // MARK: - Acceptance #7: Structural Mirror & Encoded JSON Forbidden-Key Scan

    func testReturnableWireTypesContainNoForbiddenCredentialPropertiesOrKeys() throws {
        // Positive control: prove both Mirror and JSON scanners catch every allowlisted secret-bearing type.
        XCTAssertFalse(scanMirrorForForbiddenFields(AirTTYEndpointCredentials(password: "canary")).isEmpty)
        XCTAssertFalse(try scanEncodedJSONForForbiddenKeys(
            AirTTYCredentialAnswer(promptID: "prompt", result: .available([.password("canary")]))
        ).isEmpty)
        let positiveControls: [(String, any Encodable)] = [
            ("AirTTYGeneratedKeyPair", AirTTYGeneratedKeyPair(
                publicKey: "ssh-ed25519 AAAA",
                privateKeyPEM: "PEM",
                privateKeyPath: "/tmp/id",
                publicKeyPath: "/tmp/id.pub",
                fingerprint: "SHA256:fp",
                comment: "test"
            )),
            ("AirTTYPromptAnswer", AirTTYPromptAnswer(accepted: true, secret: "canary")),
        ]
        for (name, value) in positiveControls {
            XCTAssertFalse(
                scanMirrorForForbiddenFields(value).isEmpty,
                "Positive control failed: Mirror scanner must detect secret fields on \(name)"
            )
            XCTAssertFalse(
                try scanEncodedJSONForForbiddenKeys(value).isEmpty,
                "Positive control failed: JSON scanner must detect secret keys on \(name)"
            )
        }

        // 1. Scan ALL non-null golden fixtures outside the explicit allowlist.
        let allowedSecretGoldens: Set<String> = [
            "keygen.response.json",
            "prompts.request.json",
            "prompts.challenge.request.json",
            "prompts.cancel.request.json",
            "p2-09/prompts.credential.available.request.json",
            "p2-09/prompts.credential.available.privateKey.request.json",
            "p2-09/prompts.credential.available.certificatePEM.request.json",
            "p2-09/prompts.credential.available.externalKeyCertificates.request.json",
            "p2-09/prompts.credential.available.passphrase.request.json",
        ]
        for entry in ConnectionContractHarness.goldenFixtureRegistry where !entry.isNullPlaceholder && !allowedSecretGoldens.contains(entry.filename) {
            let data = try ConnectionContractHarness.loadContractFixture(named: entry.filename)
            let parsed = try ContractJSONValue.parse(data)
            let jsonViolations = findForbiddenJSONKeys(in: parsed, path: "$")
            XCTAssertEqual(
                jsonViolations,
                [],
                "Golden fixture \(entry.filename) must not contain forbidden credential keys: \(jsonViolations)"
            )
        }

        // 2. Scan ALL returnable / long-lived Swift types recursively via Mirror AND JSON encoding.
        let hop = AirTTYConnectionHop(
            id: "bastion-outer",
            host: "198.51.100.10",
            port: 2222,
            username: "jump",
            authMethod: "privateKey",
            privateKeyPath: "/tmp/hop",
            identityFiles: ["/tmp/hop"],
            certificatePath: "/tmp/hop-cert.pub",
            identityAgent: "none",
            externalKeys: [AirTTYExternalKeySpec(keyRef: "se://jump/1", publicKey: "ecdsa-sha2-nistp256 AAAA")],
            inlineIdentity: AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: Self.validEd25519Pub, hasCertificate: true
            ),
            credentialRef: .jump(UUID())
        )
        let target = AirTTYConnectionTarget(
            serverID: "srv-struct-1",
            host: "192.0.2.10",
            port: 22,
            username: "ops",
            authMethod: "privateKey",
            privateKeyPath: "/tmp/id",
            identityFiles: ["/tmp/id"],
            certificatePath: "/tmp/id-cert.pub",
            identityAgent: "none",
            externalKeys: [AirTTYExternalKeySpec(keyRef: "se://target/1", publicKey: "ecdsa-sha2-nistp256 AAAA")],
            inlineIdentity: AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: Self.validEd25519Pub, hasCertificate: true
            ),
            jumpChain: [hop],
            credentialRef: .server(UUID())
        )
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 12, bypassTUN: false, observedAt: Self.sampleDate)
        let step = AirTTYRouteStep(kind: .direct, engine: .sshcore)
        let plan = AirTTYRoutePlan(target: target, candidates: [step], reason: "ok")
        let error = AirTTYConnError.credentialsNotAllowed()
        let control = AirTTYPTYControlState(role: .controller, writeMode: "exclusive")
        let sessionInfo = AirTTYPTYSessionInfo(
            ptySessionID: "pty-1",
            shellGeneration: 1,
            name: "shell",
            nameIsDefault: true,
            opener: .init(kind: .thisDevice, deviceName: "Mac", shareID: nil, shareLabel: nil, shareExpiresAt: nil),
            route: route,
            serverID: target.serverID,
            labels: ["k": "v"],
            attachments: [.init(deviceName: "Mac", isController: true)],
            cols: 80,
            rows: 24,
            baseOffset: 0,
            currentOffset: 0,
            exited: false,
            exitCode: nil,
            createdAt: Self.sampleDate,
            lastActivityAt: Self.sampleDate,
            detachedAt: nil
        )
        let prompt = AirTTYPrompt(
            promptID: "p-1", sessionID: "s-1", kind: .password, host: "192.0.2.10", port: 22,
            username: "ops", title: "Password"
        )
        let forwardStatus = AirTTYForwardStatus(ruleID: "r-1", state: .authRequired, boundAddress: "")
        let sessionState = AirTTYSessionState.failed(error: error)
        let snapshot = AirTTYSessionSnapshot(route: route, state: sessionState)

        let encodableReturnableTypes: [(String, any Encodable)] = [
            ("AirTTYExternalKeySpec", AirTTYExternalKeySpec(keyRef: "se://k", publicKey: Self.validEd25519Pub)),
            ("AirTTYInlineIdentity", AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: Self.validEd25519Pub, hasCertificate: true
            )),
            ("AirTTYConnectionHop", hop),
            ("AirTTYConnectionTarget", target),
            ("AirTTYRoute", route),
            ("AirTTYRouteStep", step),
            ("AirTTYRoutePlan", plan),
            ("AirTTYTicketResponse", AirTTYTicketResponse(ticket: "t-1", sessionID: "s-1", expiresAt: Self.sampleDate, plan: plan)),
            ("AirTTYForwardsStatusQuery", AirTTYForwardsStatusQuery(serverID: target.serverID)),
            ("AirTTYForwardsStatusResponse", AirTTYForwardsStatusResponse(ok: true, serverID: target.serverID, statuses: [forwardStatus])),
            ("AirTTYForwardsSyncResponse", AirTTYForwardsSyncResponse(ok: true, serverID: target.serverID, statuses: [forwardStatus])),
            ("AirTTYSessionCloseResponse", AirTTYSessionCloseResponse(ok: true, closed: true)),
            ("AirTTYEvictResponse", AirTTYEvictResponse(ok: true, serverID: target.serverID, evicted: 1)),
            ("AirTTYProbeStage", AirTTYProbeStage(name: "tcp", label: "TCP", status: "ok", durationMs: 5, detail: "ok")),
            ("AirTTYProbeReport", AirTTYProbeReport(
                ok: true, tcpConnectMs: 5, jumpConnectMs: 0, sshHandshakeMs: 10, totalMs: 15,
                serverVersion: "SSH-2.0-Test", hostKeyAlgorithm: "ssh-ed25519", hostKeyFingerprint: "SHA256:fp",
                availableAuthMethods: ["publickey"], authenticated: true, remoteSystemSummary: "Linux",
                failedStage: "", error: "", stages: [], engine: .sshcore, engineReasons: [], route: route
            )),
            ("AirTTYDeployKeyResult", AirTTYDeployKeyResult(ok: true, alreadyInstalled: false, fingerprint: "SHA256:fp", message: "ok")),
            ("AirTTYCWDRequest", AirTTYCWDRequest(sessionID: "s-1")),
            ("AirTTYCWDResponse", AirTTYCWDResponse(ok: true, sessionID: "s-1", cwd: "/tmp")),
            ("AirTTYAgentsResponse", AirTTYAgentsResponse(ok: true, agents: [AirTTYAgentSocketCandidate(kind: "system", path: "/tmp/agent")])),
            ("AirTTYEngineOptionsRequest", AirTTYEngineOptionsRequest(target: target)),
            ("AirTTYEngineOptions", AirTTYEngineOptions(
                auto: .init(engine: .sshcore),
                sshcore: .init(available: true),
                openssh: .init(available: true)
            )),
            ("AirTTYTrustEntry", AirTTYTrustEntry(
                id: "0123456789abcdef", host: "192.0.2.10", port: 22, algorithm: "ssh-ed25519",
                fingerprintSHA256: "SHA256:fp", publicKey: "ssh-ed25519 AAAA", source: .app, addedAt: Self.sampleDate
            )),
            ("AirTTYTrustAcceptRequest", AirTTYTrustAcceptRequest(host: "192.0.2.10", port: 22, publicKey: "ssh-ed25519 AAAA", replace: false)),
            ("AirTTYTrustDeleteRequest", AirTTYTrustDeleteRequest(target: target)),
            ("AirTTYConnectionPreferences", AirTTYConnectionPreferences(bypassTUN: false, perHost: [:], bypassTUNSupported: true)),
            ("AirTTYPrompt", prompt),
            ("AirTTYPromptClosedEvent", AirTTYPromptClosedEvent(promptID: "p-1", sessionID: "s-1", reason: .answered)),
            ("AirTTYRouteEvent", AirTTYRouteEvent(sessionID: "s-1", route: route)),
            ("AirTTYStateEvent", AirTTYStateEvent(sessionID: "s-1", state: .failed, error: error)),
            ("AirTTYSessionState", sessionState),
            ("AirTTYPTYSessionInfo", sessionInfo),
            ("AirTTYPTYSessionList", AirTTYPTYSessionList(sessions: [sessionInfo])),
            ("AirTTYPTYControlMessage.session", AirTTYPTYControlMessage.session(.init(
                ptySessionId: "pty-1", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, control: control
            ))),
            ("AirTTYPTYControlMessage.route", AirTTYPTYControlMessage.route(.init(route: route))),
            ("AirTTYExecExitPayload", AirTTYExecExitPayload(exitCode: 0, error: error)),
            ("AirTTYMonitorRouteMessage", AirTTYMonitorRouteMessage(route: route)),
            ("AirTTYConnError", error),
            ("AirTTYControlHello", AirTTYControlHello(protocol: .local, instanceId: "inst-1")),
            ("AirTTYProtocolHandshake", AirTTYProtocolHandshake.local),
        ]

        for (name, value) in encodableReturnableTypes {
            let mirrorHits = scanMirrorForForbiddenFields(value)
            XCTAssertEqual(mirrorHits, [], "Mirror scan found forbidden fields on \(name): \(mirrorHits)")
            let jsonHits = try scanEncodedJSONForForbiddenKeys(value)
            XCTAssertEqual(jsonHits, [], "JSON key scan found forbidden keys on \(name): \(jsonHits)")
        }

        // Also scan non-Encodable long-lived Swift state types via Mirror.
        let nonEncodableLongLived: [(String, Any)] = [
            ("AirTTYSessionSnapshot", snapshot),
            ("AirTTYPromptRequest", AirTTYPromptRequest(context: .init(source: .foreground), target: target)),
            ("AirTTYTerminalAttachedInfo", AirTTYTerminalAttachedInfo(
                sessionID: "s-1", ptySessionID: "pty-1", route: route, resumed: false,
                replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false
            )),
            ("AirTTYTargetIdentityMetadata", AirTTYTargetIdentityMetadata(
                wirePrivateKeyPath: "/tmp/id",
                expandedIdentityFiles: ["/tmp/id"],
                certificatePath: "/tmp/id-cert.pub",
                identityAgent: "none",
                externalKeys: target.externalKeys,
                inlineIdentity: target.inlineIdentity
            )),
            ("ConnectionEventState", ConnectionEventState(
                prompts: [prompt.id: prompt],
                ptySessions: [sessionInfo.ptySessionID: sessionInfo],
                sessions: ["s-1": snapshot],
                link: .up(epoch: "e1"),
                promptRequests: ["s-1": AirTTYPromptRequest(context: .init(source: .foreground), target: target)]
            )),
        ]
        for (name, value) in nonEncodableLongLived {
            let mirrorHits = scanMirrorForForbiddenFields(value)
            XCTAssertEqual(mirrorHits, [], "Mirror scan found forbidden fields on \(name): \(mirrorHits)")
        }
    }

    // MARK: - Acceptance #8: Old netd without `conn.credentialSplit` sends ZERO credential bytes

    func testOldNetdWithoutCredentialSplitCapabilitySendsZeroCredentialBytes() async throws {
        var oldHandshake = AirTTYProtocolHandshake.local
        oldHandshake.capabilities = AirTTYProtocolHandshake.baseline.filter {
            $0 != AirTTYProtocolHandshake.credentialSplitCapability
        }
        let server = ConnectionSocketScript()
        await server.enqueue(scriptHello, try .hello(instance: "pre-p209", handshake: oldHandshake))
        let client = ConnectionClient(transport: server)

        let canaryCreds = makeCanaryCredentials()
        let context = AirTTYConnectionRequestContext(source: .background)
        let forwardRule = ForwardSpec(id: "fwd-1", kind: .local, bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)

        let operations: [(String, @Sendable () async throws -> Void)] = [
            ("openPTY", {
                _ = try await client.openPTY(
                    connectionTestTarget, size: connectionTestSize, term: "xterm",
                    interactive: false, credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
            ("openExec", {
                _ = try await client.openExec(
                    connectionTestTarget, command: "id", interactive: false,
                    credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
            ("openSFTP", {
                _ = try await client.openSFTP(
                    connectionTestTarget, interactive: false,
                    credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
            ("openMonitor", {
                _ = try await client.openMonitor(
                    connectionTestTarget, interactive: false,
                    credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
            ("syncForwards", {
                _ = try await client.syncForwards(
                    serverID: connectionTestTarget.serverID, target: connectionTestTarget,
                    rules: [forwardRule], interactive: false,
                    credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
            ("maintenance.test", {
                _ = try await client.maintenance.test(
                    connectionTestTarget, interactive: false,
                    credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
            ("maintenance.deployKey", {
                _ = try await client.maintenance.deployKey(
                    connectionTestTarget, publicKey: "ssh-ed25519 AAAA test", interactive: false,
                    credentialSource: fixedSource(canaryCreds), requestContext: context
                )
            }),
        ]

        for (label, operation) in operations {
            do {
                try await operation()
                XCTFail("Expected upgradeRequired for \(label) when conn.credentialSplit is absent")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.code, .upgradeRequired, label)
                XCTAssertEqual(error.upgrade?.target, .localNetd, label)
                XCTAssertEqual(
                    error.upgrade?.missingCapabilities,
                    [AirTTYProtocolHandshake.credentialSplitCapability],
                    label
                )
            }
        }

        let ticketCount = await server.requestCount(scriptTicket)
        let forwardsCount = await server.requestCount("POST /v1/conn/forwards/sync")
        let testCount = await server.requestCount("POST /v1/conn/test")
        let deployCount = await server.requestCount("POST /v1/conn/deploy-key")
        let helloCount = await server.requestCount(scriptHello)
        XCTAssertEqual([ticketCount, forwardsCount, testCount, deployCount], [0, 0, 0, 0])
        XCTAssertEqual(helloCount, 1)

        // Confirm the lone hello request itself contained zero canary strings.
        let helloReq = try await server.request(scriptHello)
        let helloPayload = String(decoding: helloReq.body, as: UTF8.self)
        for canary in Self.canaries {
            XCTAssertFalse(helloPayload.contains(canary), "Canary leaked into hello request")
        }
        await server.stop()
    }

    // MARK: - Local Resume Guard & Wire Encoding Verification

    /// R2: pure resume never reads the source, never sends credentials / Offer / Handle and never changes version.
    func testOpenPTYResumeNeverReadsSourceOrSendsAuthority() async throws {
        let server = ConnectionSocketScript()
        let client = ConnectionClient(transport: server)
        let resume = AirTTYPTYResume(ptySessionID: "pty-existing", resumeOffset: 0)
        let source = P209R2CountingSource(credentials: makeCanaryCredentials())
        _ = try? await client.openPTY(
            connectionTestTarget,
            size: connectionTestSize,
            term: "xterm",
            resume: resume,
            interactive: false,
            credentialSource: source,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(source.readCount, 0)
        if await server.requestCount(scriptTicket) > 0 {
            let request = try await server.request(scriptTicket)
            XCTAssertNil(request.headers["airtty-auth-offer"])
            XCTAssertNil(request.headers["airtty-auth-handle"])
            let body = String(decoding: request.body, as: UTF8.self)
            XCTAssertFalse(body.contains("\"credentials\""))
            XCTAssertFalse(body.contains("\"configVersion\""))
        }
        await server.stop()
    }

    func testCompatibleClientSendsNoMaterialOnBusinessRoutes() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "business", try AttachmentWireFixture.sseSnapshot(epoch: "business")))
        let client = ConnectionClient(transport: server)
        let creds = makeCanaryCredentials()
        let context = AirTTYConnectionRequestContext(source: .background)

        // Non-auth routes must never contain a `credentials` key.
        await server.enqueue("POST /v1/conn/plan", .response(body: try wireFixture("plan.response.json")))
        await server.enqueue("POST /v1/conn/engine-options", .response(body: try wireFixture("q48/engine-options.response.json")))
        await server.enqueue("DELETE /v1/conn/trust", .response(status: "204 No Content"))
        await server.enqueue("POST /v1/conn/cwd", .response(body: try wireFixture("cwd.response.json")))

        _ = try await client.plan(connectionTestTarget)
        _ = try await client.maintenance.engineOptions(target: connectionTestTarget)
        try await client.trust.reset(target: connectionTestTarget)
        _ = try await client.maintenance.cwd(sessionID: "session-example")

        for route in ["POST /v1/conn/plan", "POST /v1/conn/engine-options", "DELETE /v1/conn/trust", "POST /v1/conn/cwd"] {
            let sent = try await server.request(route)
            let parsed = try ContractJSONValue.parse(sent.body)
            XCTAssertEqual(findForbiddenJSONKeys(in: parsed, path: "$"), [], "Non-auth route \(route) leaked credential keys")
        }

        let source = P209R2CountingSource(credentials: creds)
        await server.enqueue("POST /v1/conn/test", .response(body: try wireFixture("test.response.json")))
        await server.enqueue("POST /v1/conn/deploy-key", .response(body: try wireFixture("deploy-key.response.json")))
        await server.enqueue("POST /v1/conn/forwards/sync", .response(body: try wireFixture("forwards.sync.response.json")))

        _ = try await client.maintenance.test(connectionTestTarget, interactive: false, credentialSource: source, requestContext: context)
        _ = try await client.maintenance.deployKey(
            connectionTestTarget, publicKey: "ssh-ed25519 AAAA", interactive: false, credentialSource: source, requestContext: context
        )
        _ = try await client.syncForwards(
            serverID: connectionTestTarget.serverID,
            target: connectionTestTarget,
            rules: [ForwardSpec(id: "fwd-1", kind: .local, bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)],
            interactive: false,
            credentialSource: source,
            requestContext: context
        )

        for route in ["POST /v1/conn/test", "POST /v1/conn/deploy-key", "POST /v1/conn/forwards/sync"] {
            let sent = try await server.request(route)
            guard case .object(let obj) = try ContractJSONValue.parse(sent.body) else {
                return XCTFail("Expected JSON object on \(route)")
            }
            XCTAssertNil(obj["credentials"], route)
            XCTAssertNotNil(obj["requestId"], route)
            XCTAssertNotNil(sent.headers["airtty-instance"], route)
            XCTAssertEqual(source.readCount, 0)
            XCTAssertEqual(findForbiddenJSONKeys(in: .object(obj), path: "$"), [])
            if let targetNode = obj["target"] {
                XCTAssertEqual(findForbiddenJSONKeys(in: targetNode, path: "$.target"), [], "Target on \(route) must be credential-free")
            }
        }
        await server.stop()
    }

    // MARK: - AirTTYTerminalAttachment Credential Lifecycle

    func testTerminalAttachmentRestoreNeverCallsCredentialSourceAndPassesNilCredentials() async throws {
        #if DEBUG
        let service = FakeConnectionService()
        let source = CountingCredentialSource {
            AirTTYEndpointCredentials(password: "on-demand-keychain-secret")
        }
        let resume = AirTTYPTYResume(ptySessionID: "hosted-pty-1", resumeOffset: 0)
        let attachment = AirTTYTerminalAttachment(
            service: service,
            target: connectionTestTarget,
            size: connectionTestSize,
            term: "xterm-256color",
            credentialSource: source,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(scanMirrorForCredentialTypes(attachment, canaries: Self.canaries), [])

        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.restore(resume))
        let first = await events.next()
        guard case .attached(let info) = first else {
            return XCTFail("Expected .attached, got \(String(describing: first))")
        }
        XCTAssertTrue(info.resumed)
        let calls = await source.callCount
        XCTAssertEqual(calls, 0, "Pure restore (resume != nil) must never call credentialSource")
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertEqual(service.openedPTYRequests[0].resume, resume)
        XCTAssertEqual(scanMirrorForCredentialTypes(service, canaries: Self.canaries), [])
        await attachment.close()
        #endif
    }

    func testTerminalAttachmentNewResumeAndRecreateNeverPreReadMaterial() async throws {
        #if DEBUG
        let service = FakeConnectionService()
        await service.emitLink(.up(epoch: "e1"))
        let source = CountingCredentialSource { AirTTYEndpointCredentials(password: "CANARY_TARGET_PASSWORD_P209") }
        let attachment = AirTTYTerminalAttachment(
            service: service,
            target: connectionTestTarget,
            size: connectionTestSize,
            term: "xterm-256color",
            credentialSource: source,
            requestContext: .init(source: .foreground)
        )
        var events = attachment.events.makeAsyncIterator()
        await attachment.start(.new)

        let firstHandle = try await nextAirTTYTestEvent(service.openedPTYHandles, "initial openPTY")
        let firstEvent = await events.next()
        guard case .attached(let initialInfo) = firstEvent else {
            return XCTFail("Expected initial .attached, got \(String(describing: firstEvent))")
        }
        XCTAssertFalse(initialInfo.resumed)
        _ = await events.next()
        _ = await events.next()

        let callsAfterNew = await source.callCount
        XCTAssertEqual(callsAfterNew, 0)
        XCTAssertEqual(service.openedPTYRequests.count, 1)
        XCTAssertNil(service.openedPTYRequests[0].resume)

        // Recover an existing hosted session, without a credential prompt.
        let unavailable = AirTTYConnError(code: .daemonUnavailable, message: "daemon down", stage: .channel)
        firstHandle.interruptTransport(unavailable)
        let restarting1 = await events.next()
        XCTAssertEqual(restarting1, .daemonRestarting)
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "e2"))
        let resumedHandle = try await nextAirTTYTestEvent(service.openedPTYHandles, "resumed openPTY")
        var resumedInfo: AirTTYTerminalAttachedInfo?
        while let event = await events.next() {
            if case .attached(let info) = event { resumedInfo = info; break }
        }
        XCTAssertTrue(try XCTUnwrap(resumedInfo).resumed)
        let callsAfterSurvivingResume = await source.callCount
        XCTAssertEqual(callsAfterSurvivingResume, 0)
        XCTAssertNotNil(service.openedPTYRequests[1].resume)

        // Hosted session disappeared, so recreate it without prompting for material.
        let notFound = AirTTYConnError(code: .sessionNotFound, message: "session gone", stage: .channel)
        service.enqueueError(notFound, for: .openPTY)
        resumedHandle.interruptTransport(unavailable)
        var sawRestarting2 = false
        while let event = await events.next() {
            if event == .daemonRestarting { sawRestarting2 = true; break }
        }
        XCTAssertTrue(sawRestarting2)
        await service.emitLink(.down)
        await service.emitLink(.up(epoch: "e3"))

        var recreatedInfo: AirTTYTerminalAttachedInfo?
        while let event = await events.next() {
            if case .attached(let info) = event { recreatedInfo = info; break }
        }
        let recreated = try XCTUnwrap(recreatedInfo)
        XCTAssertTrue(recreated.replacedSession)
        XCTAssertFalse(recreated.resumed)

        let callsAfterRecreate = await source.callCount
        XCTAssertEqual(callsAfterRecreate, 0)
        XCTAssertEqual(service.openedPTYRequests.count, 4)
        XCTAssertNotNil(service.openedPTYRequests[2].resume)
        XCTAssertNil(service.openedPTYRequests[3].resume)

        // Deep recursive Mirror scan of BOTH attachment and FakeConnectionService must find ZERO retained secrets!
        XCTAssertEqual(scanMirrorForCredentialTypes(attachment, canaries: Self.canaries), [])
        XCTAssertEqual(scanMirrorForCredentialTypes(service, canaries: Self.canaries), [])

        await attachment.close()
        #endif
    }

    func testOneTimeCredentialSourceConsumesOnceAndClears() async throws {
        let creds = AirTTYEndpointCredentials(password: Self.canaries[0])
        let source = AirTTYQuickConnectCredentialSource(target: connectionTestTarget, oneTimeTarget: creds)
        let ctx = AirTTYConnectionRequestContext(source: .foreground)
        let prompt = p209Prompt(source)
        let first = try await source.credentials(for: prompt, target: connectionTestTarget, context: ctx)
        let second = try await source.credentials(for: prompt, target: connectionTestTarget, context: ctx)
        XCTAssertEqual(first?.password, creds.password)
        XCTAssertNil(second)
    }

    func testOneTimeInputIsScopedToSelectedAttemptAndRequestedFields() async throws {
        let source = AirTTYQuickConnectCredentialSource(target: connectionTestTarget, oneTimeTarget: makeCanaryCredentials())
        let context = AirTTYConnectionRequestContext(source: .foreground)
        let password = try await source.credentials(for: p209Prompt(source), target: connectionTestTarget, context: context)
        XCTAssertEqual(password, AirTTYEndpointCredentials(password: Self.canaries[0]))
        let key = p209Prompt(source, need: .privateKey)
        let otherAttempt = AirTTYCredentialPrompt(kind: .credential, promptID: "other", flightID: key.flightID,
            attemptID: "other", requestIDs: key.requestIDs, serverID: key.serverID, endpoint: key.endpoint,
            credentialRevision: key.credentialRevision, need: key.need)
        let wrong = try await source.credentials(for: otherAttempt, target: connectionTestTarget, context: context)
        XCTAssertNil(wrong)
        let selected = try await source.credentials(for: key, target: connectionTestTarget, context: context)
        XCTAssertEqual(selected, AirTTYEndpointCredentials(privateKeyPEM: Self.canaries[1]))
        let duplicate = try await source.credentials(for: key, target: connectionTestTarget, context: context)
        XCTAssertNil(duplicate)
    }

    // MARK: - Canary Redaction & Model Invariants

    func testCanaryRedactionAndStrictModelInvariants() throws {
        let endpoint = makeCanaryCredentials()
        let promptRequest = AirTTYPromptRequest(context: .init(source: .foreground), target: connectionTestTarget)

        let inspectedDescriptions = [
            String(describing: endpoint),
            String(reflecting: endpoint),
            String(describing: promptRequest),
            String(reflecting: promptRequest),
            String(describing: connectionTestTarget),
            String(reflecting: connectionTestTarget),
        ]
        for text in inspectedDescriptions {
            for canary in Self.canaries {
                XCTAssertFalse(text.contains(canary), "Canary leaked into description: \(text)")
            }
        }
        XCTAssertEqual(endpoint.description, "<redacted AirTTYEndpointCredentials>")

        // Verify `AirTTYConnError.credentialsNotAllowed()` matches the frozen P2-09 golden fixture.
        let goldenErrorData = try ConnectionContractHarness.loadContractFixture(
            named: "p2-09/error.invalidRequest.credentialsNotAllowed.json"
        )
        let goldenError = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: goldenErrorData)
        XCTAssertEqual(AirTTYConnError.credentialsNotAllowed(), goldenError)

        // Verify `AirTTYConnectionHop` rejects empty or whitespace-only `id` on decode.
        let emptyHopJSON = Data(#"{"id":"   ","host":"198.51.100.10","port":22,"username":"jump","authMethod":"agent"}"#.utf8)
        XCTAssertThrowsError(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnectionHop.self, from: emptyHopJSON))

        // Verify `AirTTYInlineIdentity` rejects `kind: "none", hasCertificate: false, keyType: "ssh-ed25519"`.
        let invalidInlineJSON = Data(#"{"kind":"none","keyType":"ssh-ed25519","hasCertificate":false}"#.utf8)
        XCTAssertThrowsError(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYInlineIdentity.self, from: invalidInlineJSON))
    }

    // MARK: - Helpers

    private func scanMirrorForForbiddenFields(_ value: Any, path: String = "$") -> [String] {
        var hits: [String] = []
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            let label = child.label ?? "[]"
            let nextPath = "\(path).\(label)"
            if Self.forbiddenCredentialKeys.contains(label.lowercased()) {
                hits.append(nextPath)
            }
            hits.append(contentsOf: scanMirrorForForbiddenFields(child.value, path: nextPath))
        }
        return hits
    }

    private func scanMirrorForCredentialTypes(_ root: Any, canaries: [String] = []) -> [String] {
        var visited = Set<ObjectIdentifier>()
        var hits: [String] = []
        let encodedCanaries = canaries.map { Data($0.utf8).base64EncodedString() }

        func walk(_ value: Any, path: String) {
            if value is AirTTYEndpointCredentials {
                hits.append("\(path):type(\(type(of: value)))")
                return
            }
            if let text = value as? String {
                for (idx, canary) in canaries.enumerated() {
                    if text.contains(canary) || text.contains(encodedCanaries[idx]) {
                        hits.append("\(path):canary[\(idx)]")
                    }
                }
                return
            }
            if let data = value as? Data, let text = String(data: data, encoding: .utf8) {
                for (idx, canary) in canaries.enumerated() {
                    if text.contains(canary) || text.contains(encodedCanaries[idx]) {
                        hits.append("\(path):data-canary[\(idx)]")
                    }
                }
                return
            }
            let mirror = Mirror(reflecting: value)
            if mirror.displayStyle == .class {
                let oid = ObjectIdentifier(value as AnyObject)
                if !visited.insert(oid).inserted { return }
            }
            for (index, child) in mirror.children.enumerated() {
                let label = child.label ?? "[\(index)]"
                walk(child.value, path: "\(path).\(label)")
            }
        }

        walk(root, path: "$")
        return hits
    }

    private func scanEncodedJSONForForbiddenKeys(_ value: any Encodable) throws -> [String] {
        let data = try AirTTYConnectionJSON.makeEncoder().encode(AnyEncodableBox(value))
        let parsed = try ContractJSONValue.parse(data)
        return findForbiddenJSONKeys(in: parsed, path: "$")
    }

    private func findForbiddenJSONKeys(in value: ContractJSONValue, path: String) -> [String] {
        switch value {
        case .object(let map):
            var hits: [String] = []
            for (key, child) in map.sorted(by: { $0.key < $1.key }) {
                let nextPath = "\(path).\(key)"
                if Self.forbiddenCredentialKeys.contains(key.lowercased()) {
                    hits.append(nextPath)
                }
                hits.append(contentsOf: findForbiddenJSONKeys(in: child, path: nextPath))
            }
            return hits
        case .array(let items):
            var hits: [String] = []
            for (index, item) in items.enumerated() {
                hits.append(contentsOf: findForbiddenJSONKeys(in: item, path: "\(path)[\(index)]"))
            }
            return hits
        default:
            return []
        }
    }
}

private struct AnyEncodableBox: Encodable {
    private let encodeBody: (Encoder) throws -> Void
    init(_ value: any Encodable) {
        self.encodeBody = { try value.encode(to: $0) }
    }
    func encode(to encoder: Encoder) throws {
        try encodeBody(encoder)
    }
}

private actor CountingCredentialSource: AirTTYCredentialSource {
    nonisolated let snapshot = AirTTYAuthSnapshot.standalone(for: connectionTestTarget)
    nonisolated func isCurrent(for target: AirTTYConnectionTarget) -> Bool { true }
    private let provider: @Sendable () -> AirTTYEndpointCredentials?
    private(set) var callCount = 0

    init(provider: @escaping @Sendable () -> AirTTYEndpointCredentials?) {
        self.provider = provider
    }

    func credentials(
        for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget,
        context: AirTTYConnectionRequestContext
    ) async throws -> AirTTYEndpointCredentials? {
        callCount += 1
        return provider()
    }
}
