import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

final class P209Closure1CoreTests: XCTestCase {
    private static let validEd25519Pub =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"

    // MARK: - Item 3 [P1 / R5]: Cancel after HTTP/1.1 200 OK headers (and mid-body) must drain sessionId and close session

    func testR5_TicketCancelAfterHeadersReceivedClosesSessionAndThrowsCancellationError() async throws {
        let server = ConnectionSocketScript()
        let ticketBody = try wireFixture("ticket.response.json")
        let headersSent = ConnectionScriptGate()
        let releaseBody = ConnectionScriptGate()

        let headersOnly = Data(
            ("HTTP/1.1 200 OK\r\nContent-Length: \(ticketBody.count)\r\nContent-Type: application/json\r\n\r\n").utf8
        )
        await server.enqueue(
            scriptTicket,
            ConnectionScriptReply(
                wireData: headersOnly,
                steps: [
                    .signal(headersSent),
                    .wait(releaseBody),
                    .write(ticketBody),
                ],
                allowClientDisconnect: true
            )
        )
        await server.enqueue(
            "POST /v1/conn/sessions/session-example/close",
            .response(body: try wireFixture("sessions.close.response.json"))
        )

        await server.enqueue(scriptEvents, .stream(epoch: "ticket", try AttachmentWireFixture.sseSnapshot(epoch: "ticket")))
        let client = ConnectionClient(transport: server)
        let syntheticCreds = AirTTYEndpointCredentials(password: "p2-09-c1-synthetic-ticket-test")
        try await withSocketScriptCleanup(server: server, gates: [headersSent, releaseBody]) { _ in
            let openTask = Task {
                try await client.openPTY(
                    connectionTestTarget,
                    size: connectionTestSize,
                    term: "xterm",
                    interactive: false,
                    credentialSource: fixedSource(syntheticCreds),
                    requestContext: .init(source: .background)
                )
            }
            try await headersSent.wait("ticket 200 OK headers flushed", timeout: .seconds(5))
            // Allow client socket reader to consume the 200 response head before cancelling.
            try await Task.sleep(for: .milliseconds(50))
            openTask.cancel()
            releaseBody.release()

            do {
                let handle = try await openTask.value
                await handle.close()
                XCTFail("Expected CancellationError when cancelled after receiving ticket 200 OK headers")
            } catch is CancellationError {
                // Expected cancellation error.
            } catch {
                XCTFail("Expected CancellationError, got \(type(of: error)): \(error)")
            }

            let closeCount = await server.requestCount("POST /v1/conn/sessions/session-example/close")
            XCTAssertEqual(
                closeCount,
                1,
                "Client cancelled after receiving ticket 200 OK headers MUST read sessionId and POST /sessions/{id}/close"
            )
        }
    }

    func testR5_TicketCancelMidBodyReadClosesSessionAndThrowsCancellationError() async throws {
        let server = ConnectionSocketScript()
        let ticketBody = try wireFixture("ticket.response.json")
        let splitIndex = max(1, ticketBody.count / 2)
        let firstHalf = Data(ticketBody.prefix(splitIndex))
        let secondHalf = Data(ticketBody.dropFirst(splitIndex))

        let firstHalfSent = ConnectionScriptGate()
        let releaseSecondHalf = ConnectionScriptGate()

        let headAndFirstHalf = Data(
            ("HTTP/1.1 200 OK\r\nContent-Length: \(ticketBody.count)\r\nContent-Type: application/json\r\n\r\n").utf8
        ) + firstHalf
        await server.enqueue(
            scriptTicket,
            ConnectionScriptReply(
                wireData: headAndFirstHalf,
                steps: [
                    .signal(firstHalfSent),
                    .wait(releaseSecondHalf),
                    .write(secondHalf),
                ],
                allowClientDisconnect: true
            )
        )
        await server.enqueue(
            "POST /v1/conn/sessions/session-example/close",
            .response(body: try wireFixture("sessions.close.response.json"))
        )

        await server.enqueue(scriptEvents, .stream(epoch: "ticket", try AttachmentWireFixture.sseSnapshot(epoch: "ticket")))
        let client = ConnectionClient(transport: server)
        let syntheticCreds = AirTTYEndpointCredentials(password: "p2-09-c1-synthetic-ticket-midbody")
        try await withSocketScriptCleanup(server: server, gates: [firstHalfSent, releaseSecondHalf]) { _ in
            let openTask = Task {
                try await client.openPTY(
                    connectionTestTarget,
                    size: connectionTestSize,
                    term: "xterm",
                    interactive: false,
                    credentialSource: fixedSource(syntheticCreds),
                    requestContext: .init(source: .background)
                )
            }
            try await firstHalfSent.wait("ticket partial body flushed", timeout: .seconds(5))
            try await Task.sleep(for: .milliseconds(50))
            openTask.cancel()
            releaseSecondHalf.release()

            do {
                let handle = try await openTask.value
                await handle.close()
                XCTFail("Expected CancellationError when cancelled mid-body")
            } catch is CancellationError {
                // Expected cancellation error.
            } catch {
                XCTFail("Expected CancellationError, got \(type(of: error)): \(error)")
            }

            let closeCount = await server.requestCount("POST /v1/conn/sessions/session-example/close")
            XCTAssertEqual(
                closeCount,
                1,
                "Client cancelled mid-body on ticket 200 OK MUST finish bounded body read and POST /sessions/{id}/close"
            )
        }
    }

    // MARK: - Item 4(b) [P0 / Point 3]: AirTTYQuickConnectCredentialSource preserves inlineIdentity & authMethod

    func testPoint3_QuickConnectCredentialSourcePreservesInlineIdentityAndAuthMethodAfterConsumption() async throws {
        let registry = AirTTYCredentialBindingRegistry()
        let jump = SSHJumpChannel(
            name: "bastion",
            host: "198.51.100.10",
            port: 2222,
            username: "jump",
            authentication: .password
        )
        registry.performJumpMutation(jump)

        let hopID = jump.id.uuidString.lowercased()
        let hop = AirTTYConnectionHop(
            id: hopID,
            host: jump.host,
            port: jump.port,
            username: jump.username,
            authMethod: "password",
            credentialRef: .jump(jump.id)
        )
        let expectedInline = AirTTYInlineIdentity(
            kind: .privateKey,
            keyType: "ssh-ed25519",
            publicKey: Self.validEd25519Pub,
            hasCertificate: false
        )
        let quickTarget = AirTTYConnectionTarget(
            serverID: "quick-point3-1",
            host: "192.0.2.42",
            port: 22,
            username: "ops",
            authMethod: "privateKey",
            inlineIdentity: expectedInline,
            jumpChain: [hop],
            credentialRef: nil
        )
        let jumpCreds = AirTTYEndpointCredentials(password: "jump-placeholder-val")
        let boundJumpSource = AirTTYBoundCredentialSource(
            snapshot: registry.snapshot(for: quickTarget),
            registry: registry,
            jumpOnly: true
        ) { _, prompt, _ in
            prompt.endpoint.recordID == hopID ? jumpCreds : nil
        }
        let targetPEMCreds = AirTTYEndpointCredentials(
            privateKeyPEM: "-----BEGIN OPENSSH PRIVATE KEY-----\nPLACEHOLDER\n-----END OPENSSH PRIVATE KEY-----"
        )
        let source = AirTTYQuickConnectCredentialSource(
            target: quickTarget,
            oneTimeTarget: targetPEMCreds,
            jumpSource: boundJumpSource
        )
        let ctx = AirTTYConnectionRequestContext(source: .foreground)

        // The source never rewrites the target: its snapshot names the declared identity verbatim.
        XCTAssertEqual(source.snapshot.binding.declaration.inlineIdentity, expectedInline)
        XCTAssertEqual(source.snapshot.binding.declaration.authMethod, "privateKey")
        XCTAssertTrue(source.isCurrent(for: quickTarget))

        let key = p209Prompt(source, need: .privateKey)
        let hopPrompt = p209Prompt(source, hop: 0)
        let first = try await source.credentials(for: key, target: quickTarget, context: ctx)
        let firstJump = try await source.credentials(for: hopPrompt, target: quickTarget, context: ctx)
        XCTAssertEqual(first, targetPEMCreds)
        XCTAssertEqual(firstJump, jumpCreds)

        let second = try await source.credentials(for: key, target: quickTarget, context: ctx)
        let secondJump = try await source.credentials(for: hopPrompt, target: quickTarget, context: ctx)
        XCTAssertNil(second, "One-time target credentials must not be cached")
        XCTAssertEqual(secondJump, jumpCreds, "Saved jump credentials must still re-resolve")
        XCTAssertEqual(source.snapshot.binding.declaration.inlineIdentity, expectedInline)
    }

    // MARK: - Item 1 [P0 / R2]: AirTTYCredentialBindingRegistry verified password write

    func testR2_CredentialBindingRegistryWriteVerifiedPasswordGuardsAgainstEditDeleteABAAndJumpMutation() throws {
        let registry = AirTTYCredentialBindingRegistry()
        var stored: [AirTTYCredentialRef: String] = [:]

        let jumpA = SSHJumpChannel(name: "jump-a", host: "198.51.100.10", port: 2222, username: "jump", authentication: .password)
        let serverA = ServerDefinition(
            name: "host-a", host: "192.0.2.10", port: 22, username: "ops",
            authentication: .password, usesSSHConfig: false, jumpChannelID: jumpA.id
        )
        let unrelated = ServerDefinition(
            name: "other", host: "192.0.2.99", port: 22, username: "other",
            authentication: .password, usesSSHConfig: false
        )
        registry.performJumpMutation(jumpA) { stored[.jump(jumpA.id)] = "tag:jump-a" }
        registry.performServerMutation(serverA) { stored[.server(serverA.id)] = "tag:init-a" }
        registry.performServerMutation(unrelated) { stored[.server(unrelated.id)] = "tag:other" }

        let targetA = try serverA.sshConfiguration(jumpChain: [jumpA]).connectionTarget { _ in AirTTYTargetIdentityMetadata() }
        let bindingA = registry.snapshot(for: targetA)

        // Editing an unrelated server must NOT invalidate serverA's password confirmation.
        var editedUnrelated = unrelated
        editedUnrelated.host = "192.0.2.100"
        registry.performServerMutation(editedUnrelated) { stored[.server(unrelated.id)] = "tag:other-2" }
        let unmutatedOutcome = registry.writeConfirmedPassword(
            snapshot: bindingA, target: targetA, reference: .server(serverA.id)
        ) {
            stored[.server(serverA.id)] = "tag:confirmed-a"
        }
        XCTAssertEqual(unmutatedOutcome, .written)
        XCTAssertEqual(stored[.server(serverA.id)], "tag:confirmed-a")

        // Mutating serverA's host to B invalidates late confirmation for A (0 overwrite of B).
        var serverB = serverA
        serverB.host = "203.0.113.55"
        registry.performServerMutation(serverB) { stored[.server(serverA.id)] = "tag:host-b" }
        let afterHostEdit = registry.writeConfirmedPassword(
            snapshot: bindingA, target: targetA, reference: .server(serverA.id)
        ) {
            stored[.server(serverA.id)] = "tag:stale-a"
        }
        XCTAssertEqual(afterHostEdit, .discarded)
        XCTAssertEqual(stored[.server(serverA.id)], "tag:host-b")

        // ABA revert back to host A still rejects old bindingA.
        registry.performServerMutation(serverA) { stored[.server(serverA.id)] = "tag:reverted-b" }
        let afterABA = registry.writeConfirmedPassword(
            snapshot: bindingA, target: targetA, reference: .server(serverA.id)
        ) {
            stored[.server(serverA.id)] = "tag:stale-aba"
        }
        XCTAssertEqual(afterABA, .discarded)
        XCTAssertEqual(stored[.server(serverA.id)], "tag:reverted-b")

        // Same-host explicit password mutation invalidates earlier in-flight confirmation.
        let bindingBeforeSameHostSave = registry.snapshot(for: targetA)
        registry.performServerMutation(serverA) { stored[.server(serverA.id)] = "tag:manual-new" }
        let afterSameHostMutation = registry.writeConfirmedPassword(
            snapshot: bindingBeforeSameHostSave, target: targetA, reference: .server(serverA.id)
        ) {
            stored[.server(serverA.id)] = "tag:stale-same-host"
        }
        XCTAssertEqual(afterSameHostMutation, .discarded)
        XCTAssertEqual(stored[.server(serverA.id)], "tag:manual-new")

        // Jump hop prompt confirmation succeeds while unmutated, discards after jump host edit.
        let jumpBinding = registry.snapshot(for: targetA)
        let jumpWrite = registry.writeConfirmedPassword(
            snapshot: jumpBinding, target: targetA, reference: .jump(jumpA.id), jumpHop: 0
        ) {
            stored[.jump(jumpA.id)] = "tag:jump-confirmed"
        }
        XCTAssertEqual(jumpWrite, .written)
        XCTAssertEqual(stored[.jump(jumpA.id)], "tag:jump-confirmed")

        var editedJump = jumpA
        editedJump.host = "198.51.100.77"
        registry.performJumpMutation(editedJump) { stored[.jump(jumpA.id)] = "tag:jump-b" }
        let staleJumpWrite = registry.writeConfirmedPassword(
            snapshot: jumpBinding, target: targetA, reference: .jump(jumpA.id), jumpHop: 0
        ) {
            stored[.jump(jumpA.id)] = "tag:jump-stale"
        }
        XCTAssertEqual(staleJumpWrite, .discarded)
        XCTAssertEqual(stored[.jump(jumpA.id)], "tag:jump-b")

        // Server deletion discards late confirmation.
        registry.performJumpMutation(jumpA)
        registry.performServerMutation(serverA) { stored[.server(serverA.id)] = "tag:alive" }
        let bindingBeforeDelete = registry.snapshot(for: targetA)
        registry.performServerDeletion(id: serverA.id) { stored.removeValue(forKey: .server(serverA.id)) }
        let afterDelete = registry.writeConfirmedPassword(
            snapshot: bindingBeforeDelete, target: targetA, reference: .server(serverA.id)
        ) {
            stored[.server(serverA.id)] = "tag:resurrected"
        }
        XCTAssertEqual(afterDelete, .discarded)
        XCTAssertNil(stored[.server(serverA.id)])
    }
}
