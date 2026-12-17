import CryptoKit
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class P209Rework1CoreTests: XCTestCase {
    private static let validEd25519Pub =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
    private static let validFIDO2Pub =
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4fAAAABHNzaDo="

    private static let canaries = [
        "CANARY_R1_TARGET_PW_2026",
        "CANARY_R1_TARGET_PEM_2026",
        "CANARY_R1_TARGET_PASS_2026",
        "CANARY_R1_TARGET_CERT_2026",
        "CANARY_R1_EXT_CERT_2026",
        "CANARY_R1_HOP1_PW_2026",
    ]

    private func makeCanaryCredentials() -> AirTTYEndpointCredentials {
        AirTTYEndpointCredentials(
            password: Self.canaries[0], privateKeyPEM: Self.canaries[1], passphrase: Self.canaries[2],
            certificatePEM: Self.canaries[3], externalKeyCertificates: ["se://identity/r1": Self.canaries[4]]
        )
    }

    // MARK: - R1-Swift (S1 + B.9-2): externalSign structured signRequest & RFC 4252 §7

    func testR1_ExternalSignPromptWireContractRejectsPromptTextAndRequiresSignRequest() throws {
        let signReq = AirTTYExternalSignRequest(
            sessionIdentifier: Data("session-id-bytes-32-for-rfc4252!".utf8).base64EncodedString(),
            user: "ops",
            service: "ssh-connection",
            algorithm: "ecdsa-sha2-nistp256",
            keyRef: "se://identity/test-1",
            fingerprint: "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA"
        )
        let extPrompt = AirTTYPrompt(
            promptID: "p-ext-1",
            sessionID: "s-ext-1",
            kind: .externalSign,
            host: "192.0.2.10",
            port: 22,
            username: "ops",
            keyRef: signReq.keyRef,
            algorithm: signReq.algorithm,
            fingerprint: signReq.fingerprint,
            title: "Approve signing",
            instruction: signReq.keyRef,
            promptText: "",
            signRequest: signReq
        )

        // 1. Encode externalSign: MUST omit "promptText" and include "signRequest".
        let encoded = try AirTTYConnectionJSON.makeEncoder().encode(extPrompt)
        guard case .object(let obj) = try ContractJSONValue.parse(encoded) else {
            return XCTFail("Expected JSON object")
        }
        XCTAssertNil(obj["promptText"], "externalSign prompt must omit promptText on encode")
        XCTAssertNotNil(obj["signRequest"], "externalSign prompt must include signRequest on encode")

        let decoder = AirTTYConnectionJSON.makeDecoder()
        let decoded = try decoder.decode(AirTTYPrompt.self, from: encoded)
        XCTAssertEqual(decoded.promptText, "")
        XCTAssertEqual(decoded.signRequest, signReq)

        // 2. Decode externalSign with "promptText" present: MUST reject.
        let extWithPromptText = Data(#"""
        {
          "promptId": "p-1",
          "sessionId": "s-1",
          "kind": "externalSign",
          "host": "192.0.2.10",
          "port": 22,
          "username": "ops",
          "keyRef": "se://identity/test-1",
          "algorithm": "ecdsa-sha2-nistp256",
          "fingerprint": "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA",
          "title": "Approve",
          "instruction": "",
          "promptText": "ZXhhbXBsZQ==",
          "echo": false,
          "signRequest": {
            "sessionIdentifier": "c2Vzc2lvbi1pZA==",
            "user": "ops",
            "service": "ssh-connection",
            "algorithm": "ecdsa-sha2-nistp256",
            "keyRef": "se://identity/test-1",
            "fingerprint": "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA"
          }
        }
        """#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYPrompt.self, from: extWithPromptText))

        // 3. Decode externalSign missing "signRequest" or invalid base64 sessionIdentifier: MUST reject.
        let extMissingSignReq = Data(#"""
        {
          "promptId": "p-2",
          "sessionId": "s-1",
          "kind": "externalSign",
          "host": "192.0.2.10",
          "port": 22,
          "username": "ops",
          "algorithm": "ecdsa-sha2-nistp256",
          "fingerprint": "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA",
          "title": "Approve",
          "instruction": "",
          "echo": false
        }
        """#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYPrompt.self, from: extMissingSignReq))

        let extBadBase64 = Data(#"""
        {
          "promptId": "p-bad",
          "sessionId": "s-1",
          "kind": "externalSign",
          "host": "192.0.2.10",
          "port": 22,
          "username": "ops",
          "algorithm": "ecdsa-sha2-nistp256",
          "fingerprint": "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA",
          "title": "Approve",
          "instruction": "",
          "echo": false,
          "signRequest": {
            "sessionIdentifier": "!!!not-base64!!!",
            "user": "ops",
            "service": "ssh-connection",
            "algorithm": "ecdsa-sha2-nistp256",
            "keyRef": "se://identity/test-1",
            "fingerprint": "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA"
          }
        }
        """#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYPrompt.self, from: extBadBase64))

        // 4. Decode non-externalSign with "signRequest" present: MUST reject.
        let passwordWithSignReq = Data(#"""
        {
          "promptId": "p-3",
          "sessionId": "s-1",
          "kind": "password",
          "host": "192.0.2.10",
          "port": 22,
          "username": "ops",
          "algorithm": "",
          "fingerprint": "",
          "title": "Password",
          "instruction": "",
          "promptText": "Password:",
          "echo": false,
          "signRequest": {
            "sessionIdentifier": "c2Vzc2lvbi1pZA==",
            "user": "ops",
            "service": "ssh-connection",
            "algorithm": "ecdsa-sha2-nistp256",
            "keyRef": "se://identity/test-1",
            "fingerprint": "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA"
          }
        }
        """#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYPrompt.self, from: passwordWithSignReq))

        // 5. Encode non-externalSign: ALWAYS encodes promptText (even "") and omits signRequest.
        let emptyPromptText = AirTTYPrompt(
            promptID: "p-4", sessionID: "s-1", kind: .hostKeyChanged, host: "192.0.2.10", port: 22,
            username: "ops", title: "Changed", promptText: "", signRequest: signReq
        )
        let encodedNonExt = try AirTTYConnectionJSON.makeEncoder().encode(emptyPromptText)
        guard case .object(let nonExtObj) = try ContractJSONValue.parse(encodedNonExt) else {
            return XCTFail("Expected JSON object")
        }
        XCTAssertEqual(nonExtObj["promptText"], .string(""))
        XCTAssertNil(nonExtObj["signRequest"])
    }

    func testR1_ExternalSignPayloadBuildsExactRFC4252BytesForBareKeyAndCertificateAndRejectsMismatch() throws {
        let sessionID = Data((1...32).map(UInt8.init))
        let parsedBare = try AirTTYOpenSSHPublicKey.parsePublicKey(Self.validEd25519Pub)
        let bareReq = AirTTYExternalSignRequest(
            sessionIdentifier: sessionID.base64EncodedString(),
            user: "deploy",
            service: "ssh-connection",
            algorithm: "ssh-ed25519",
            keyRef: "se://identity/bare",
            fingerprint: parsedBare.fingerprintSHA256
        )

        let builtBare = try AirTTYExternalSignPayload.build(
            signRequest: bareReq,
            authorizedKeyOrCertLine: Self.validEd25519Pub
        )
        var expectedBare = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(sessionID, to: &expectedBare)
        expectedBare.append(50)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("deploy".utf8), to: &expectedBare)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-connection".utf8), to: &expectedBare)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("publickey".utf8), to: &expectedBare)
        expectedBare.append(1)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-ed25519".utf8), to: &expectedBare)
        AirTTYOpenSSHPublicKey.appendSSHString(parsedBare.wireBlob, to: &expectedBare)
        XCTAssertEqual(builtBare, expectedBare)

        // Cert-backed key reconstruction
        var certBlob = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-ed25519-cert-v01@openssh.com".utf8), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(repeating: 0xAB, count: 32), to: &certBlob) // nonce
        AirTTYOpenSSHPublicKey.appendSSHString(Data((0..<32).map(UInt8.init)), to: &certBlob) // ed25519 pk
        let certLine = "ssh-ed25519-cert-v01@openssh.com \(certBlob.base64EncodedString()) test-cert"
        let certFP = AirTTYOpenSSHPublicKey.sha256Fingerprint(of: certBlob)
        let certReq = AirTTYExternalSignRequest(
            sessionIdentifier: sessionID.base64EncodedString(),
            user: "deploy",
            service: "ssh-connection",
            algorithm: "ssh-ed25519-cert-v01@openssh.com",
            keyRef: "se://identity/cert",
            fingerprint: certFP
        )
        let builtCert = try AirTTYExternalSignPayload.build(signRequest: certReq, authorizedKeyOrCertLine: certLine)
        var expectedCert = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(sessionID, to: &expectedCert)
        expectedCert.append(50)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("deploy".utf8), to: &expectedCert)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-connection".utf8), to: &expectedCert)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("publickey".utf8), to: &expectedCert)
        expectedCert.append(1)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-ed25519-cert-v01@openssh.com".utf8), to: &expectedCert)
        AirTTYOpenSSHPublicKey.appendSSHString(certBlob, to: &expectedCert)
        XCTAssertEqual(builtCert, expectedCert)

        // Mismatched fingerprint -> rejected
        var wrongFP = bareReq
        wrongFP.fingerprint = "SHA256:WrongFingerprint000000000000000000000000000"
        XCTAssertThrowsError(try AirTTYExternalSignPayload.build(signRequest: wrongFP, authorizedKeyOrCertLine: Self.validEd25519Pub)) {
            XCTAssertEqual($0 as? AirTTYExternalSignError, .fingerprintMismatch(expected: wrongFP.fingerprint, actual: parsedBare.fingerprintSHA256))
        }

        // Mismatched algorithm -> rejected
        var wrongAlgo = bareReq
        wrongAlgo.algorithm = "ecdsa-sha2-nistp256"
        XCTAssertThrowsError(try AirTTYExternalSignPayload.build(signRequest: wrongAlgo, authorizedKeyOrCertLine: Self.validEd25519Pub)) {
            XCTAssertEqual($0 as? AirTTYExternalSignError, .algorithmMismatch(requested: "ecdsa-sha2-nistp256", keyType: "ssh-ed25519"))
        }
    }

    // MARK: - R2 (S2): Bound platform credential sources invalidate on host/user/jump edits

    func testR2_S2_BoundCredentialSourceInvalidatesOnHostReaddressUsernameChangeJumpEditAndDelete() async throws {
        let registry = AirTTYCredentialBindingRegistry()
        let passwords = OSAllocatedUnfairLock<[AirTTYCredentialRef: String]>(initialState: [:])

        let jumpA = SSHJumpChannel(name: "jump-a", host: "198.51.100.10", port: 2222, username: "jumpuser", authentication: .password)
        let jumpB = SSHJumpChannel(name: "jump-b", host: "198.51.100.20", port: 2222, username: "jumpuser", authentication: .password)
        let serverA = ServerDefinition(
            name: "server-a", host: "192.0.2.10", port: 22, username: "ops",
            authentication: .password, usesSSHConfig: false, jumpChannelID: jumpA.id
        )
        let unrelated = ServerDefinition(
            name: "other", host: "192.0.2.99", port: 22, username: "other",
            authentication: .password, usesSSHConfig: false
        )

        registry.performJumpMutation(jumpA) { passwords.withLock { $0[.jump(jumpA.id)] = "PW_JUMP_A" } }
        registry.performJumpMutation(jumpB) { passwords.withLock { $0[.jump(jumpB.id)] = "PW_JUMP_B" } }
        registry.performServerMutation(serverA) { passwords.withLock { $0[.server(serverA.id)] = "PW_HOST_A" } }
        registry.performServerMutation(unrelated) { passwords.withLock { $0[.server(unrelated.id)] = "PW_OTHER" } }

        let targetA = try serverA.sshConfiguration(jumpChain: [jumpA]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        let makeSource: (AirTTYConnectionTarget) -> AirTTYBoundCredentialSource = { tgt in
            return AirTTYBoundCredentialSource(snapshot: registry.snapshot(for: tgt), registry: registry) { verified, prompt, _ in
                let ref = prompt.endpoint.role == "transit"
                    ? verified.jumpHops[prompt.endpoint.index].credentialRef : verified.credentialRef
                guard let ref, let password = passwords.withLock({ $0[ref] }) else { return nil }
                return AirTTYEndpointCredentials(password: password)
            }
        }

        let ctx = AirTTYConnectionRequestContext(source: .foreground)
        let oldSourceForHostEdit = makeSource(targetA)
        let initial = try await oldSourceForHostEdit.credentials(for: p209Prompt(oldSourceForHostEdit), target: targetA, context: ctx)
        XCTAssertEqual(initial?.password, "PW_HOST_A")
        let jumpPrompt = p209Prompt(oldSourceForHostEdit, hop: 0)
        let initialJump = try await oldSourceForHostEdit.credentials(for: jumpPrompt, target: targetA, context: ctx)
        XCTAssertEqual(initialJump?.password, "PW_JUMP_A")

        // Editing an unrelated server MUST NOT invalidate serverA's source.
        var editedUnrelated = unrelated
        editedUnrelated.host = "192.0.2.100"
        registry.performServerMutation(editedUnrelated) { passwords.withLock { $0[.server(unrelated.id)] = "PW_OTHER_2" } }
        let afterUnrelated = try await oldSourceForHostEdit.credentials(for: p209Prompt(oldSourceForHostEdit), target: targetA, context: ctx)
        XCTAssertEqual(afterUnrelated?.password, "PW_HOST_A")

        // 1. Re-address saved server A (SAME UUID) from host A -> host B and save password B!
        var readdressed = serverA
        readdressed.host = "203.0.113.55"
        registry.performServerMutation(readdressed) { passwords.withLock { $0[.server(serverA.id)] = "PW_HOST_B" } }
        let leakedToOldA = try await oldSourceForHostEdit.credentials(for: p209Prompt(oldSourceForHostEdit), target: targetA, context: ctx)
        XCTAssertNil(leakedToOldA, "Old terminal source MUST NOT receive host B's password after re-addressing same UUID")

        // Even if server is reverted back to host A later (ABA), old source remains permanently invalidated.
        registry.performServerMutation(serverA) { passwords.withLock { $0[.server(serverA.id)] = "PW_HOST_B_STILL" } }
        let afterABA = try await oldSourceForHostEdit.credentials(for: p209Prompt(oldSourceForHostEdit), target: targetA, context: ctx)
        XCTAssertNil(afterABA)

        // 2. Username change on same UUID -> invalidates old source.
        let sourceBeforeUserChange = makeSource(targetA)
        let beforeUser = try await sourceBeforeUserChange.credentials(for: p209Prompt(sourceBeforeUserChange), target: targetA, context: ctx)
        XCTAssertNotNil(beforeUser)
        var changedUser = serverA
        changedUser.username = "root"
        registry.performServerMutation(changedUser) { passwords.withLock { $0[.server(serverA.id)] = "PW_ROOT" } }
        let afterUserChange = try await sourceBeforeUserChange.credentials(for: p209Prompt(sourceBeforeUserChange), target: targetA, context: ctx)
        XCTAssertNil(afterUserChange)

        // 3. Jump hop replaced on same server UUID -> invalidates old source.
        registry.performServerMutation(serverA) { passwords.withLock { $0[.server(serverA.id)] = "PW_HOST_A" } }
        let sourceBeforeJumpReplace = makeSource(targetA)
        let beforeJumpReplace = try await sourceBeforeJumpReplace.credentials(for: p209Prompt(sourceBeforeJumpReplace), target: targetA, context: ctx)
        XCTAssertNotNil(beforeJumpReplace)
        var swappedJump = serverA
        swappedJump.jumpChannelID = jumpB.id
        registry.performServerMutation(swappedJump) { passwords.withLock { $0[.server(serverA.id)] = "PW_SWAPPED" } }
        let afterJumpReplace = try await sourceBeforeJumpReplace.credentials(for: p209Prompt(sourceBeforeJumpReplace), target: targetA, context: ctx)
        XCTAssertNil(afterJumpReplace)

        // 4. Jump hop itself re-addressed -> invalidates server source referencing it.
        registry.performServerMutation(serverA) { passwords.withLock { $0[.server(serverA.id)] = "PW_HOST_A" } }
        let sourceBeforeJumpEdit = makeSource(targetA)
        let beforeJumpEdit = try await sourceBeforeJumpEdit.credentials(for: p209Prompt(sourceBeforeJumpEdit), target: targetA, context: ctx)
        XCTAssertNotNil(beforeJumpEdit)
        var editedJumpA = jumpA
        editedJumpA.host = "198.51.100.99"
        registry.performJumpMutation(editedJumpA) { passwords.withLock { $0[.jump(jumpA.id)] = "PW_JUMP_A_NEW" } }
        let afterJumpEdit = try await sourceBeforeJumpEdit.credentials(for: p209Prompt(sourceBeforeJumpEdit), target: targetA, context: ctx)
        XCTAssertNil(afterJumpEdit)

        // 5. Server deletion -> invalidates source.
        registry.performJumpMutation(jumpA)
        let sourceBeforeDelete = makeSource(targetA)
        let beforeDelete = try await sourceBeforeDelete.credentials(for: p209Prompt(sourceBeforeDelete), target: targetA, context: ctx)
        XCTAssertNotNil(beforeDelete)
        registry.performServerDeletion(id: serverA.id) { _ = passwords.withLock { $0.removeValue(forKey: .server(serverA.id)) } }
        let afterDelete = try await sourceBeforeDelete.credentials(for: p209Prompt(sourceBeforeDelete), target: targetA, context: ctx)
        XCTAssertNil(afterDelete)
    }

    func testR3_S6_FakeConnectionServiceRetainsNoMaterialOnSuccessAndError() async throws {
        #if DEBUG
        let service = FakeConnectionService()
        let creds = makeCanaryCredentials()
        let ctx = AirTTYConnectionRequestContext(source: .background)
        let rule = ForwardSpec(id: "fwd-1", kind: .local, bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)

        let source = P209R2CountingSource(credentials: creds)
        // Success paths
        let pty = try await service.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            interactive: false, credentialSource: source, requestContext: ctx
        )
        await pty.close()
        let exec = try await service.openExec(
            connectionTestTarget, command: "id", interactive: false, credentialSource: source, requestContext: ctx
        )
        await exec.close()
        let sftp = try await service.openSFTP(
            connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx
        )
        await sftp.close()
        let monitor = try await service.openMonitor(
            connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx
        )
        await monitor.close()
        _ = try await service.syncForwards(
            serverID: connectionTestTarget.serverID, target: connectionTestTarget, rules: [rule],
            interactive: false, credentialSource: source, requestContext: ctx
        )
        _ = try await service.maintenance.test(
            connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx
        )
        _ = try await service.maintenance.deployKey(
            connectionTestTarget, publicKey: Self.validEd25519Pub,
            interactive: false, credentialSource: source, requestContext: ctx
        )

        // Error paths
        let boom = AirTTYConnError(code: .authFailed, message: "boom", stage: .auth)
        service.enqueueError(boom, for: .openPTY)
        _ = try? await service.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            interactive: false, credentialSource: source, requestContext: ctx
        )
        service.fakeMaintenance.enqueueError(boom, for: .test)
        _ = try? await service.maintenance.test(
            connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx
        )

        XCTAssertEqual(source.readCount, 0)

        // Positive control: prove deep Mirror scanner catches a 3-level nested secret & base64-encoded canary.
        final class NestedBox { let items: [[String]]; init(_ v: [[String]]) { items = v } }
        let b64Canary = Data(Self.canaries[0].utf8).base64EncodedString()
        XCTAssertFalse(deepMirrorScanForSecrets(NestedBox([[b64Canary]]), canaries: Self.canaries).isEmpty)

        let hits = deepMirrorScanForSecrets(service, canaries: Self.canaries)
        XCTAssertEqual(hits, [], "FakeConnectionService must retain ZERO credentials or canaries: \(hits)")
        #endif
    }

    // MARK: - R3-Swift (S7 Ticket Cancel / Upgrade Failure Cleanup)

    func testR3_S7_ConnectionClientClosesUnconsumedTicketOnUpgradeFailureAndCancel() async throws {
        // Case 1: stream upgrade fails right after POST /v1/conn/ticket succeeds -> must POST /sessions/{id}/close.
        let server = ConnectionSocketScript()
        let ticketData = try wireFixture("ticket.response.json")
        await server.enqueue(scriptTicket, .response(body: ticketData))
        await server.enqueue(
            "GET /v1/conn/stream/pty?ticket=example-single-use-ticket",
            .response(
                status: "500 Internal Server Error",
                body: Data(#"{"code":"internal","message":"upgrade failed","retryable":false,"stage":"channel"}"#.utf8)
            )
        )
        await server.enqueue(
            "POST /v1/conn/sessions/session-example/close",
            .response(body: try wireFixture("sessions.close.response.json"))
        )

        await server.enqueue(scriptEvents, .stream(epoch: "upgrade", try AttachmentWireFixture.sseSnapshot(epoch: "upgrade")))
        let client = ConnectionClient(transport: server)
        do {
            _ = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                interactive: false, credentialSource: fixedSource(makeCanaryCredentials()),
                requestContext: .init(source: .background)
            )
            XCTFail("Expected upgrade failure")
        } catch {}
        let closeCountOnError = await server.requestCount("POST /v1/conn/sessions/session-example/close")
        XCTAssertEqual(closeCountOnError, 1)
        await server.stop()

        // Case 2: Task cancels while stream upgrade is blocked after ticket was issued -> must POST /sessions/{id}/close.
        let cancelServer = ConnectionSocketScript()
        let upgradeStarted = ConnectionScriptGate()
        let releaseUpgrade = ConnectionScriptGate()
        await cancelServer.enqueue(scriptTicket, .response(body: ticketData))
        await cancelServer.enqueue(
            "GET /v1/conn/stream/pty?ticket=example-single-use-ticket",
            .response(
                status: "500 Cancelled",
                beforeResponse: [.signal(upgradeStarted), .wait(releaseUpgrade)],
                allowClientDisconnect: true
            )
        )
        await cancelServer.enqueue(
            "POST /v1/conn/sessions/session-example/close",
            .response(body: try wireFixture("sessions.close.response.json"))
        )

        await cancelServer.enqueue(scriptEvents, .stream(epoch: "cancel", try AttachmentWireFixture.sseSnapshot(epoch: "cancel")))
        let cancelClient = ConnectionClient(transport: cancelServer)
        let openTask = Task {
            try await cancelClient.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                interactive: false, credentialSource: fixedSource(makeCanaryCredentials()),
                requestContext: .init(source: .background)
            )
        }
        try await upgradeStarted.wait("upgrade request reached server", timeout: .seconds(5))
        openTask.cancel()
        releaseUpgrade.release()
        _ = await openTask.result

        let closeCountOnCancel = await cancelServer.requestCount("POST /v1/conn/sessions/session-example/close")
        XCTAssertEqual(closeCountOnCancel, 1)
        await cancelServer.stop()
    }

    // MARK: - R5 (S8.1 Pre-Encode Credential Gate)

    func testR5_S8_ForbiddenRoutesReadNoSourceAndSendNoAuthority() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "routes", try AttachmentWireFixture.sseSnapshot(epoch: "routes")))
        let client = ConnectionClient(transport: server)
        let creds = makeCanaryCredentials()
        let source = P209R2CountingSource(credentials: creds)
        let ctx = AirTTYConnectionRequestContext(source: .background)

        let localTarget = AirTTYConnectionTarget(serverID: "srv-local", local: true)
        let peerTarget = AirTTYConnectionTarget(serverID: "srv-peer", peerNodeID: "node-1", peerService: .peer)
        let disabledRule = ForwardSpec(id: "fwd-off", enabled: false, kind: .local, bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)

        let forbiddenOps: [(String, @Sendable () async throws -> Void)] = [
            ("openPTY(local)", {
                _ = try await client.openPTY(localTarget, size: connectionTestSize, term: "xterm", interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("openPTY(peer)", {
                _ = try await client.openPTY(peerTarget, size: connectionTestSize, term: "xterm", interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("openExec(local)", {
                _ = try await client.openExec(localTarget, command: "id", interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("openSFTP(peer)", {
                _ = try await client.openSFTP(peerTarget, interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("openMonitor(peer)", {
                _ = try await client.openMonitor(peerTarget, interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("syncForwards(target=nil)", {
                _ = try await client.syncForwards(serverID: "srv-1", target: nil, rules: [], interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("syncForwards(0 enabled rules)", {
                _ = try await client.syncForwards(serverID: connectionTestTarget.serverID, target: connectionTestTarget, rules: [disabledRule], interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("maintenance.test(peer)", {
                _ = try await client.maintenance.test(peerTarget, interactive: false, credentialSource: source, requestContext: ctx)
            }),
            ("maintenance.deployKey(peer)", {
                _ = try await client.maintenance.deployKey(peerTarget, publicKey: Self.validEd25519Pub, interactive: false, credentialSource: source, requestContext: ctx)
            }),
        ]

        for (_, op) in forbiddenOps {
            _ = try? await op()
        }
        // Zero material reads; whatever reached the wire carries no credentials, Offer, Handle or configVersion.
        XCTAssertEqual(source.readCount, 0)
        for key in [scriptTicket, "POST /v1/conn/forwards/sync", "POST /v1/conn/test", "POST /v1/conn/deploy-key"] {
            for index in 0..<(await server.requestCount(key)) {
                let request = try await server.request(key, index: index)
                XCTAssertNil(request.headers["airtty-auth-offer"], key)
                XCTAssertNil(request.headers["airtty-auth-handle"], key)
                let text = String(decoding: request.body, as: UTF8.self)
                XCTAssertFalse(text.contains(Self.canaries[0]), key)
                XCTAssertFalse(text.contains("\"credentials\""), key)
            }
        }
        let baselineTests = await server.requestCount("POST /v1/conn/test")

        // Host SSH and subnet still use local authentication, with material pulled only on demand.
        let hostSSHTarget = AirTTYConnectionTarget(
            serverID: "srv-hostssh", host: "127.0.0.1", port: 22, username: "macuser",
            peerNodeID: "node-mac-1", peerService: .hostSSH
        )
        let subnetTarget = AirTTYConnectionTarget(
            serverID: "srv-subnet", host: "10.0.0.8", port: 22, username: "ops",
            peerNodeID: "node-exit-1", peerService: .subnet
        )
        for target in [hostSSHTarget, subnetTarget] {
            await server.enqueue(r2TestRoute, try r2TestReply())
            let eligible = P209R2CountingSource(target: target, credentials: creds)
            _ = try await client.maintenance.test(target, interactive: false, credentialSource: eligible, requestContext: ctx)
            XCTAssertEqual(eligible.readCount, 0)
        }
        let allowedTests = await server.requestCount("POST /v1/conn/test")
        XCTAssertEqual(allowedTests - baselineTests, 2)
        await server.stop()
    }

    // MARK: - R7-Swift (B4): Quick-connect separates one-time target creds from saved jump creds

    func testR7_B4_QuickConnectRetainsSavedJumpCredentialsAfterOneTimeTargetConsumed() async throws {
        let registry = AirTTYCredentialBindingRegistry()
        let jump = SSHJumpChannel(name: "bastion", host: "198.51.100.10", port: 2222, username: "jump", authentication: .password)
        registry.performJumpMutation(jump)

        let hopID = jump.id.uuidString.lowercased()
        let hop = AirTTYConnectionHop(
            id: hopID, host: jump.host, port: jump.port, username: jump.username,
            authMethod: "password", credentialRef: .jump(jump.id)
        )
        let quickTarget = AirTTYConnectionTarget(
            serverID: "quick-1", host: "10.0.0.42", port: 22, username: "ops",
            authMethod: "privateKey",
            inlineIdentity: AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: Self.validEd25519Pub, hasCertificate: false
            ),
            jumpChain: [hop],
            credentialRef: nil
        )
        let jumpCreds = AirTTYEndpointCredentials(password: "saved-jump-pw")
        let boundJumpSource = AirTTYBoundCredentialSource(
            snapshot: registry.snapshot(for: quickTarget),
            registry: registry,
            jumpOnly: true
        ) { _, prompt, _ in
            prompt.endpoint.recordID == hopID ? jumpCreds : nil
        }
        let targetPEMCreds = AirTTYEndpointCredentials(privateKeyPEM: "-----BEGIN OPENSSH PRIVATE KEY-----\nONE_TIME\n-----END OPENSSH PRIVATE KEY-----")
        let source = AirTTYQuickConnectCredentialSource(
            target: quickTarget,
            oneTimeTarget: targetPEMCreds,
            jumpSource: boundJumpSource
        )
        let ctx = AirTTYConnectionRequestContext(source: .foreground)

        let targetPrompt = p209Prompt(source, need: .privateKey)
        let hopPrompt = p209Prompt(source, hop: 0)
        let first = try await source.credentials(for: targetPrompt, target: quickTarget, context: ctx)
        XCTAssertEqual(first, targetPEMCreds)
        let firstHop = try await source.credentials(for: hopPrompt, target: quickTarget, context: ctx)
        XCTAssertEqual(firstHop, jumpCreds)
        let second = try await source.credentials(for: targetPrompt, target: quickTarget, context: ctx)
        XCTAssertNil(second, "One-time target credentials must not be cached")
        let secondHop = try await source.credentials(for: hopPrompt, target: quickTarget, context: ctx)
        XCTAssertEqual(secondHop, jumpCreds, "Saved jump credentials must remain resolvable")
        XCTAssertEqual(source.snapshot.binding.declaration.inlineIdentity, quickTarget.inlineIdentity)

        // Read #3: after the jump channel is re-addressed the source is no longer current (S2) and reads nothing.
        var editedJump = jump
        editedJump.host = "203.0.113.99"
        registry.performJumpMutation(editedJump)
        XCTAssertFalse(source.isCurrent(for: quickTarget))
        let third = try await source.credentials(for: hopPrompt, target: quickTarget, context: ctx)
        XCTAssertNil(third, "Re-addressed jump channel must invalidate jump credential source")
    }

    // MARK: - R9-Swift (B6 + B.9-3): AirTTYInlineIdentity & OpenSSH v1 public header extraction

    func testR9_InlineIdentityValidationRequiresNonCertPublicKeyMatchingKeyType() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()

        let missingPub = Data(#"{"kind":"privateKey","keyType":"ssh-ed25519","hasCertificate":false}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYInlineIdentity.self, from: missingPub))

        let certInPub = Data(#"{"kind":"privateKey","keyType":"ssh-ed25519","publicKey":"ssh-ed25519-cert-v01@openssh.com AAAAC3NzaC1lZDI1NTE5","hasCertificate":false}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYInlineIdentity.self, from: certInPub))

        let mismatchedType = Data(#"{"kind":"privateKey","keyType":"ecdsa-sha2-nistp256","publicKey":"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f","hasCertificate":false}"#.utf8)
        XCTAssertThrowsError(try decoder.decode(AirTTYInlineIdentity.self, from: mismatchedType))

        // Valid privateKey with matching publicKey + keyType succeeds
        let validJSON = Data(#"{"kind":"privateKey","keyType":"sk-ssh-ed25519@openssh.com","publicKey":"\#(Self.validFIDO2Pub)","hasCertificate":true}"#.utf8)
        let decoded = try decoder.decode(AirTTYInlineIdentity.self, from: validJSON)
        XCTAssertEqual(decoded.kind, .privateKey)
        XCTAssertEqual(decoded.keyType, "sk-ssh-ed25519@openssh.com")
        XCTAssertEqual(decoded.publicKey, Self.validFIDO2Pub)
        XCTAssertTrue(decoded.hasCertificate)
    }

    func testR9_OpenSSHPublicKeyExtractorParsesEncryptedOpenSSHV1HeaderAndCertificates() throws {
        let parsedFIDO2 = try AirTTYOpenSSHPublicKey.parsePublicKey(Self.validFIDO2Pub)
        var raw = Data("openssh-key-v1\0".utf8)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("aes256-ctr".utf8), to: &raw)
        AirTTYOpenSSHPublicKey.appendSSHString(Data("bcrypt".utf8), to: &raw)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(repeating: 0x11, count: 24), to: &raw) // kdfoptions
        var count = UInt32(1).bigEndian
        withUnsafeBytes(of: &count) { raw.append(contentsOf: $0) }
        AirTTYOpenSSHPublicKey.appendSSHString(parsedFIDO2.wireBlob, to: &raw)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(repeating: 0xFF, count: 64), to: &raw) // encrypted ciphertext
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(raw.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----\n"

        XCTAssertEqual(AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: pem), Self.validFIDO2Pub)

        // Extract bare key from an OpenSSH certificate line
        var certBlob = Data()
        AirTTYOpenSSHPublicKey.appendSSHString(Data("ssh-ed25519-cert-v01@openssh.com".utf8), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(Data(repeating: 0x22, count: 32), to: &certBlob)
        AirTTYOpenSSHPublicKey.appendSSHString(Data((0..<32).map(UInt8.init)), to: &certBlob)
        let certLine = "ssh-ed25519-cert-v01@openssh.com \(certBlob.base64EncodedString())"
        XCTAssertEqual(AirTTYOpenSSHPublicKey.extractBarePublicKeyLine(fromCertificateLine: certLine), Self.validEd25519Pub)
    }


    /// Full-set verification instead of fixed counts: every P2-09 golden on disk is registered and vice versa.
    func testR11_GoldenRegistryCoversEveryP209GoldenOnDisk() throws {
        let disk = Set(try ConnectionContractHarness.diskGoldenFilenames().filter { $0.hasPrefix("p2-09/") })
        let registered = Set(ConnectionContractHarness.goldenFixtureRegistry.map(\.filename).filter { $0.hasPrefix("p2-09/") })
        XCTAssertEqual(registered, disk)
        XCTAssertEqual(disk.count, ConnectionContractHarness.expectedP209GoldenCount)
    }

    // MARK: - Deep Recursive Mirror Helper

    private func deepMirrorScanForSecrets(_ root: Any, canaries: [String]) -> [String] {
        var visited = Set<ObjectIdentifier>()
        var hits: [String] = []
        let encodedCanaries = canaries.map { Data($0.utf8).base64EncodedString() }

        func walk(_ value: Any, path: String) {
            if value is AirTTYEndpointCredentials {
                hits.append("\(path):type(\(type(of: value)))")
                return
            }
            if let str = value as? String {
                for (idx, canary) in canaries.enumerated() where str.contains(canary) || str.contains(encodedCanaries[idx]) {
                    hits.append("\(path):canary[\(idx)]")
                }
                return
            }
            if let data = value as? Data, let text = String(data: data, encoding: .utf8) {
                for (idx, canary) in canaries.enumerated() where text.contains(canary) || text.contains(encodedCanaries[idx]) {
                    hits.append("\(path):data-canary[\(idx)]")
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
}
