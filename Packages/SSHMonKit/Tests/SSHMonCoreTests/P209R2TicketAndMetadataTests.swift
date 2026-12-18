import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

private let ctx = AirTTYConnectionRequestContext(source: .background)
private let closeRoute = "POST /v1/conn/sessions/session-example/close"

/// P2-09-R2 §6.1 · send gate, ticket / upgrade boundaries, metadata without secrets, certificates, legacy PEM.
final class P209R2TicketAndMetadataTests: XCTestCase {
    private func checkMaterialFree(_ request: ConnectionScriptRequest) {
        XCTAssertNil(request.headers["airtty-auth-offer"])
        XCTAssertNil(request.headers["airtty-auth-handle"])
        let body = String(decoding: request.body, as: UTF8.self)
        XCTAssertFalse(body.contains("\"credentials\""))
        XCTAssertFalse(body.contains("\"configVersion\""))
    }

    private func requestID(_ request: ConnectionScriptRequest) throws -> String {
        checkMaterialFree(request)
        XCTAssertNotNil(request.headers["airtty-instance"])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        return try XCTUnwrap(body["requestId"] as? String)
    }

    func testR2ForbiddenRoutesPerformZeroCredentialReadsEncodesAndWrites() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "metadata", try AttachmentWireFixture.sseSnapshot(epoch: "metadata")))
        let client = ConnectionClient(transport: server)
        let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
        let local = AirTTYConnectionTarget(serverID: "srv-local", local: true)
        let peer = AirTTYConnectionTarget(serverID: "srv-peer", peerNodeID: "node-1", peerService: .peer)
        let resume = AirTTYPTYResume(ptySessionID: "pty-existing", resumeOffset: 0)
        let disabled = ForwardSpec(id: "fwd-off", enabled: false, kind: .local, bindPort: 8080, targetHost: "127.0.0.1", targetPort: 80)

        _ = try? await client.plan(connectionTestTarget)
        _ = try? await client.maintenance.engineOptions(target: connectionTestTarget)
        try? await client.trust.reset(target: connectionTestTarget)
        _ = try? await client.maintenance.cwd(sessionID: "session-example")
        _ = try? await client.openPTY(local, size: connectionTestSize, term: "xterm", interactive: false, credentialSource: source, requestContext: ctx)
        _ = try? await client.openExec(peer, command: "true", timeoutSeconds: 5, interactive: false, credentialSource: source, requestContext: ctx)
        _ = try? await client.openSFTP(peer, interactive: false, credentialSource: source, requestContext: ctx)
        _ = try? await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", resume: resume, interactive: false,
            credentialSource: source, requestContext: ctx
        )
        _ = try? await client.syncForwards(
            serverID: "srv-1", target: connectionTestTarget, rules: [disabled], interactive: false,
            credentialSource: source, mayAuthenticate: true, requestContext: ctx
        )
        _ = try? await client.maintenance.test(peer, interactive: false, credentialSource: source, requestContext: ctx)

        XCTAssertEqual(source.readCount, 0, "Forbidden routes read zero raw material")
        var inspected = 0
        for route in ["POST /v1/conn/plan", "POST /v1/conn/engine-options", "DELETE /v1/conn/trust", "POST /v1/conn/cwd",
                      scriptTicket, "POST /v1/conn/forwards/sync", r2TestRoute] {
            for index in 0..<(await server.requestCount(route)) {
                let request = try await server.request(route, index: index)
                checkMaterialFree(request)
                for canary in P209R2Canary.all {
                    XCTAssertFalse(String(decoding: request.body, as: UTF8.self).contains(canary), route)
                }
                inspected += 1
            }
        }
        XCTAssertGreaterThanOrEqual(inspected, 8)
        await server.stop()
    }

    func testR2IncompleteUpgradeCannotReplayOrReuseARequestID() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "metadata", try AttachmentWireFixture.sseSnapshot(epoch: "metadata")))
        let client = ConnectionClient(transport: server)
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(scriptUpgrade("exec"), .upgrade(steps: [.close], allowClientDisconnect: true))
        await server.enqueue(closeRoute, .response(body: try wireFixture("sessions.close.response.json")))
        await server.enqueue(r2TestRoute, try r2TestReply())
        let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
        do {
            let exec = try await client.openExec(
                connectionTestTarget, command: "true", timeoutSeconds: 5, interactive: false, credentialSource: source, requestContext: ctx
            )
            await exec.close()
            XCTFail("A stream that ends before its first frame must fail")
        } catch {}
        _ = try await client.maintenance.test(connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx)
        let ticket = try await server.request(scriptTicket)
        let next = try await server.request(r2TestRoute)
        XCTAssertNotEqual(try requestID(next), try requestID(ticket))
        let tickets = await server.requestCount(scriptTicket)
        XCTAssertEqual(tickets, 1)
        XCTAssertEqual(source.readCount, 0)
        await server.stop()
    }

    // Cancel before headers, after headers and mid-body. Each issued session must be closed.
    func testR2TicketCancellationBeforeHeadersAfterHeadersAndMidBody() async throws {
        let body = try wireFixture("ticket.response.json")
        let head = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nContent-Type: application/json\r\n\r\n".utf8)
        let half = max(1, body.count / 2)
        for phase in ["beforeHeaders", "afterHeaders", "midBody"] {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptEvents, .stream(epoch: "metadata", try AttachmentWireFixture.sseSnapshot(epoch: "metadata")))
            let client = ConnectionClient(transport: server)
            let reached = ConnectionScriptGate(), release = ConnectionScriptGate()
            let reply: ConnectionScriptReply = switch phase {
            case "beforeHeaders":
                ConnectionScriptReply(wireData: head + body, beforeResponse: [.signal(reached), .wait(release)], allowClientDisconnect: true)
            case "afterHeaders":
                ConnectionScriptReply(wireData: head, steps: [.signal(reached), .wait(release), .write(body)], allowClientDisconnect: true)
            default:
                ConnectionScriptReply(
                    wireData: head + body.prefix(half), steps: [.signal(reached), .wait(release), .write(Data(body.dropFirst(half)))],
                    allowClientDisconnect: true
                )
            }
            await server.enqueue(scriptTicket, reply)
            await server.enqueue(closeRoute, .response(body: try wireFixture("sessions.close.response.json")))
            await server.enqueue(r2TestRoute, try r2TestReply())
            let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
            try await withSocketScriptCleanup(server: server, gates: [reached, release]) { _ in
                let task = Task {
                    try await client.openPTY(
                        connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                        credentialSource: source, requestContext: ctx
                    )
                }
                // The server has the whole request and parked mid-response: cancelling now is, by construction, a
                // cancel after the request was written (no timing assumption about how far the client read).
                try await reached.wait("ticket \(phase)", timeout: .seconds(5))
                task.cancel()
                release.release()
                let result = await task.result
                if case .success(let handle) = result {
                    await handle.close()
                    XCTFail("\(phase): cancelled open must not return a handle")
                }
                let closes = await server.requestCount(closeRoute)
                XCTAssertEqual(closes, 1, "\(phase): the drained sessionId must be closed")
                _ = try await client.maintenance.test(connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx)
                let ticket = try await server.request(scriptTicket)
                let after = try await server.request(r2TestRoute)
                XCTAssertNotEqual(try requestID(after), try requestID(ticket), phase)
                XCTAssertEqual(source.readCount, 0)
            }
        }
    }

    func testR2UpgradeFailureRevokesUnconsumedTicket() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "metadata", try AttachmentWireFixture.sseSnapshot(epoch: "metadata")))
        let client = ConnectionClient(transport: server)
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(
            scriptUpgrade("pty"),
            .response(status: "500 Internal Server Error", body: Data(#"{"code":"internal","message":"upgrade failed","retryable":false,"stage":"channel"}"#.utf8))
        )
        await server.enqueue(closeRoute, .response(body: try wireFixture("sessions.close.response.json")))
        await server.enqueue(r2TestRoute, try r2TestReply())
        let source = P209R2CountingSource(credentials: P209R2Canary.credentials)
        _ = try? await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false, credentialSource: source, requestContext: ctx
        )
        let closes = await server.requestCount(closeRoute)
        XCTAssertEqual(closes, 1)
        _ = try await client.maintenance.test(connectionTestTarget, interactive: false, credentialSource: source, requestContext: ctx)
        let ticket = try await server.request(scriptTicket)
        let next = try await server.request(r2TestRoute)
        XCTAssertNotEqual(try requestID(next), try requestID(ticket))
        XCTAssertEqual(source.readCount, 0)
        await server.stop()
    }

    // B6 / R9: target and hop public-key / certificate metadata come from stored metadata; planning reads no PEM.
    func testR2TargetAndHopMetadataRequireNoPEMRead() async throws {
        XCTAssertNil(
            AirTTYOpenSSHPublicKey.extractPublicKeyLine(fromPEM: P209R2KeyFixtures.rsaAES128PEM),
            "An encrypted legacy PEM never yields metadata without the passphrase"
        )
        let hop = AirTTYConnectionHop(
            id: "hop-1", host: "198.51.100.5", username: "jump", authMethod: "privateKey",
            inlineIdentity: AirTTYInlineIdentity(kind: .privateKey, keyType: "ssh-rsa", publicKey: P209R2KeyFixtures.rsaDES3PublicKey)
        )
        let target = AirTTYConnectionTarget(
            serverID: "srv-meta", host: "192.0.2.40", username: "example", authMethod: "privateKey",
            inlineIdentity: AirTTYInlineIdentity(
                kind: .privateKey, keyType: "ssh-ed25519", publicKey: P209R2KeyFixtures.ed25519PublicKey,
                hasCertificate: true, certificateFingerprint: P209R2KeyFixtures.ed25519CertificateFingerprint
            ),
            jumpChain: [hop]
        )
        let registry = AirTTYCredentialBindingRegistry()
        let reads = P209R2Box(0)
        let source = AirTTYBoundCredentialSource(snapshot: registry.snapshot(for: target), registry: registry) { _, _, _ in
            reads.mutate { $0 += 1 }
            return P209R2Canary.credentials
        }
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "metadata", try AttachmentWireFixture.sseSnapshot(epoch: "metadata")))
        let client = ConnectionClient(transport: server)
        await server.enqueue("POST /v1/conn/plan", .response(body: try wireFixture("plan.response.json")))
        _ = try? await client.plan(target)
        XCTAssertTrue(source.isCurrent(for: target))
        XCTAssertEqual(reads.value, 0)
        let sent = try await server.request("POST /v1/conn/plan")
        let decoded = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnectionTarget.self, from: sent.body)
        XCTAssertEqual(decoded.inlineIdentity?.publicKey, P209R2KeyFixtures.ed25519PublicKey)
        XCTAssertEqual(decoded.inlineIdentity?.certificateFingerprint, P209R2KeyFixtures.ed25519CertificateFingerprint)
        XCTAssertEqual(decoded.jumpChain?.first?.inlineIdentity?.publicKey, P209R2KeyFixtures.rsaDES3PublicKey)
        checkMaterialFree(sent)
        await server.stop()
    }

    // B.9 / S1: the RFC 4252 payload is rebuilt locally from the bound certificate; the full-certificate
    // fingerprint and the key fingerprint never substitute; rotating the certificate invalidates the snapshot.
    func testR2ExternalSignRebuildsAndVerifiesBoundCertificatePayload() throws {
        let parsed = try AirTTYOpenSSHPublicKey.parseAuthorizedKeyOrCertificate(P209R2KeyFixtures.ed25519CertificateLine)
        XCTAssertTrue(parsed.isCertificate)
        XCTAssertEqual(parsed.fingerprintSHA256, P209R2KeyFixtures.ed25519CertificateFingerprint)
        XCTAssertNotEqual(parsed.fingerprintSHA256, P209R2KeyFixtures.ed25519KeyFingerprint)
        func request(_ fingerprint: String) -> AirTTYExternalSignRequest {
            AirTTYExternalSignRequest(
                sessionIdentifier: Data(repeating: 7, count: 32).base64EncodedString(), user: "example", service: "ssh-connection",
                algorithm: "ssh-ed25519-cert-v01@openssh.com", keyRef: "se://identity/r2", fingerprint: fingerprint
            )
        }
        let payload = try AirTTYExternalSignPayload.build(
            signRequest: request(P209R2KeyFixtures.ed25519CertificateFingerprint),
            authorizedKeyOrCertLine: P209R2KeyFixtures.ed25519CertificateLine
        )
        XCTAssertNotNil(payload.range(of: parsed.wireBlob), "The payload embeds the complete bound certificate blob")
        XCTAssertThrowsError(try AirTTYExternalSignPayload.build(
            signRequest: request(P209R2KeyFixtures.ed25519KeyFingerprint),
            authorizedKeyOrCertLine: P209R2KeyFixtures.ed25519CertificateLine
        ), "A key fingerprint must not stand in for the certificate fingerprint")

        let registry = AirTTYCredentialBindingRegistry()
        func target(_ fingerprint: String) -> AirTTYConnectionTarget {
            AirTTYConnectionTarget(
                serverID: "srv-se", host: "192.0.2.50", username: "example", authMethod: "privateKey",
                externalKeys: [AirTTYExternalKeySpec(
                    keyRef: "se://identity/r2", publicKey: P209R2KeyFixtures.ed25519PublicKey, certificateFingerprint: fingerprint
                )]
            )
        }
        let bound = target(P209R2KeyFixtures.ed25519CertificateFingerprint)
        let snapshot = registry.snapshot(for: bound)
        XCTAssertTrue(registry.isCurrent(snapshot, target: bound))
        let rotated = target("SHA256:" + Data(repeating: 9, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: ""))
        XCTAssertFalse(registry.isCurrent(snapshot, target: rotated), "Certificate rotation invalidates the old snapshot")
        XCTAssertNotEqual(registry.snapshot(for: rotated).configVersion, snapshot.configVersion)
    }

    // iOS-10 core: a real traditional encrypted RSA PEM (AES-128-CBC and DES-EDE3-CBC) yields its public key only
    // with the right passphrase; failures are typed and never fall back to another source.
    func testR2LegacyEncryptedRSAPEMRequiresPassphraseAndDecrypts() throws {
        for (pem, expected) in [
            (P209R2KeyFixtures.rsaAES128PEM, P209R2KeyFixtures.rsaAES128PublicKey),
            (P209R2KeyFixtures.rsaDES3PEM, P209R2KeyFixtures.rsaDES3PublicKey),
        ] {
            XCTAssertTrue(AirTTYLegacyEncryptedPEM.isEncrypted(pem))
            XCTAssertEqual(try AirTTYLegacyEncryptedPEM.publicKeyLine(fromPEM: pem, passphrase: P209R2KeyFixtures.passphrase), expected)
            XCTAssertThrowsError(try AirTTYLegacyEncryptedPEM.publicKeyLine(fromPEM: pem, passphrase: nil)) {
                XCTAssertEqual($0 as? AirTTYLegacyEncryptedPEM.Failure, .passphraseRequired)
            }
            XCTAssertThrowsError(try AirTTYLegacyEncryptedPEM.publicKeyLine(fromPEM: pem, passphrase: "wrong-passphrase")) {
                XCTAssertEqual($0 as? AirTTYLegacyEncryptedPEM.Failure, .undecryptable)
            }
        }
    }

    func testGoldenRequestIDsIdentifyBusinessRequests() throws {
        func object(_ name: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: wireFixture(name)) as? [String: Any])
        }
        for name in ["ticket.exec.request.json", "ticket.monitor.request.json", "ticket.sftp.request.json", "test.request.json",
                     "deploy-key.request.json", "forwards.sync.request.json",
                     "p2-09/ticket.pty.request.json", "p2-09/ticket.sftp.request.json"] {
            let body = try object(name)
            XCTAssertNotNil(body["requestId"], name)
            XCTAssertNil(body["configVersion"], name)
            XCTAssertNil(body["credentials"], name)
        }
        XCTAssertNil(try object("ticket.pty.request.json")["requestId"], "A pure resume needs no provider")
        XCTAssertTrue(AirTTYProtocolHandshake.baseline.contains(AirTTYProtocolHandshake.credentialProviderCapability))
    }
}
