#if os(macOS)
import Darwin
import Dispatch
import Foundation
import os
import Testing
@testable import SSHMonCore
@testable import SSHMonSSHMac

@Suite("MeshIPCClient readiness, cancellation, timeout, peer verification, and 428 replay")
struct MeshIPCReadinessAndHandoffTests {
    @Test("readiness returns status and instanceID from the same verified response")
    func readinessReturnsStatusAndInstanceIDFromSameVerifiedResponse() async throws {
        let firstStatus = MeshDaemonStatus(
            running: true,
            pid: Int(getpid()),
            selfNodeId: "node-alpha"
        )
        let secondStatus = MeshDaemonStatus(
            running: true,
            pid: Int(getpid()),
            selfNodeId: "node-beta"
        )
        let firstBody = try MeshJSON.makeEncoder().encode(firstStatus)
        let secondBody = try MeshJSON.makeEncoder().encode(secondStatus)

        let server = try RealUnixHTTPServer(script: [
            .respond(status: "200 OK", instance: "inst-alpha", body: Self.helloBody(instance: "inst-alpha")),
            .respond(status: "200 OK", instance: "inst-alpha", body: firstBody),
            // Next status response comes from a replacement instance; negotiator must re-verify hello before accepting.
            .respond(status: "200 OK", instance: "inst-beta", body: secondBody),
            .respond(status: "200 OK", instance: "inst-beta", body: Self.helloBody(instance: "inst-beta")),
        ])
        defer { server.stop() }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)

        let first = try await client.readiness(timeout: 2)
        #expect(first == MeshDaemonReadiness(status: firstStatus, instanceID: "inst-alpha"))

        let second = try await client.readiness(timeout: 2)
        #expect(second == MeshDaemonReadiness(status: secondStatus, instanceID: "inst-beta"))
        #expect(server.recordedRequestLines == [
            "GET /v1/conn/hello HTTP/1.1",
            "GET /v1/status HTTP/1.1",
            "GET /v1/status HTTP/1.1",
            "GET /v1/conn/hello HTTP/1.1",
        ])
    }

    @Test("atomic cancellation closes socket immediately and classifies as nil")
    func atomicCancellationClosesSocketImmediatelyAndClassifiesAsNil() async throws {
        let statusEntered = AsyncGate()
        let statusPeerClosed = AsyncGate()

        let server = try RealUnixHTTPServer(script: [
            .respond(status: "200 OK", instance: "inst-cancel", body: Self.helloBody(instance: "inst-cancel")),
            .holdUntilPeerCloses(onRequestReceived: { statusEntered.open() }, onPeerClosed: { statusPeerClosed.open() }),
        ])
        defer { server.stop() }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
        let started = ContinuousClock.now
        let task = Task { try await client.readiness(timeout: 10) }

        #expect(await statusEntered.wait(timeout: .seconds(2)))
        task.cancel()

        let thrown: (any Error)?
        do {
            _ = try await task.value
            thrown = nil
        } catch {
            thrown = error
        }
        let elapsed = started.duration(to: .now)

        let error = try #require(thrown)
        #expect(error is CancellationError)
        #expect(MeshIPCClient.classify(error) == nil)
        #expect(elapsed < .seconds(2))
        #expect(await statusPeerClosed.wait(timeout: .seconds(2)))
    }

    @Test("cancelling sole hello waiter closes hello socket and next call recovers")
    func cancellingSoleHelloWaiterClosesSocketAndNextCallRecovers() async throws {
        let helloEntered = AsyncGate()
        let helloPeerClosed = AsyncGate()
        let okStatus = MeshDaemonStatus(running: true, pid: Int(getpid()), selfNodeId: "node-recovered")
        let okBody = try MeshJSON.makeEncoder().encode(okStatus)

        let server = try RealUnixHTTPServer(script: [
            .holdUntilPeerCloses(onRequestReceived: { helloEntered.open() }, onPeerClosed: { helloPeerClosed.open() }),
            .respond(status: "200 OK", instance: "inst-after-cancel", body: Self.helloBody(instance: "inst-after-cancel")),
            .respond(status: "200 OK", instance: "inst-after-cancel", body: okBody),
        ])
        defer { server.stop() }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
        let cancelledTask = Task { try await client.readiness(timeout: 10) }
        #expect(await helloEntered.wait(timeout: .seconds(2)))
        cancelledTask.cancel()

        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
            #expect(MeshIPCClient.classify(error) == nil)
        }
        #expect(await helloPeerClosed.wait(timeout: .seconds(2)))

        let recovered = try await client.readiness(timeout: 2)
        #expect(recovered == MeshDaemonReadiness(status: okStatus, instanceID: "inst-after-cancel"))
    }

    @Test("timeout enforces sub-second whole-call deadline and closes socket")
    func timeoutEnforcesSubSecondWholeCallDeadlineAndClosesSocket() async throws {
        let statusPeerClosed = AsyncGate()
        let server = try RealUnixHTTPServer(script: [
            .respond(status: "200 OK", instance: "inst-timeout", body: Self.helloBody(instance: "inst-timeout")),
            .holdUntilPeerCloses(onRequestReceived: {}, onPeerClosed: { statusPeerClosed.open() }),
        ])
        defer { server.stop() }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
        let started = ContinuousClock.now
        do {
            _ = try await client.readiness(timeout: 0.12)
            Issue.record("Expected timeout error")
        } catch {
            let elapsed = started.duration(to: .now)
            #expect(error as? MeshIPCError == .timedOut)
            #expect(MeshIPCClient.classify(error) == .timedOut)
            #expect(elapsed < .milliseconds(800))
        }
        #expect(await statusPeerClosed.wait(timeout: .seconds(2)))

        // Non-positive and NaN timeouts fail immediately without dialing.
        for badTimeout in [0.0, -1.0, Double.nan] {
            do {
                _ = try await client.readiness(timeout: badTimeout)
                Issue.record("Expected immediate timeout for \(badTimeout)")
            } catch {
                #expect(error as? MeshIPCError == .timedOut)
                #expect(MeshIPCClient.classify(error) == .timedOut)
            }
        }
    }

    @Test("shared hello waiter timeout does not cancel sibling waiter")
    func sharedHelloWaiterTimeoutDoesNotCancelSiblingWaiter() async throws {
        let helloReceived = AsyncGate()
        let releaseHello = DispatchSemaphore(value: 0)
        let status = MeshDaemonStatus(running: true, pid: Int(getpid()), selfNodeId: "node-shared")
        let statusBody = try MeshJSON.makeEncoder().encode(status)

        let server = try RealUnixHTTPServer(script: [
            .gatedRespond(
                onRequestReceived: { helloReceived.open() },
                gate: releaseHello,
                status: "200 OK",
                instance: "inst-shared",
                body: Self.helloBody(instance: "inst-shared")
            ),
            .respond(status: "200 OK", instance: "inst-shared", body: statusBody),
        ])
        defer {
            releaseHello.signal()
            server.stop()
        }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
        let shortWaiter = Task { try await client.readiness(timeout: 0.12) }
        #expect(await helloReceived.wait(timeout: .seconds(2)))

        let longWaiter = Task { try await client.readiness(timeout: 5) }
        do {
            _ = try await shortWaiter.value
            Issue.record("Short waiter should time out")
        } catch {
            #expect(error as? MeshIPCError == .timedOut)
            #expect(MeshIPCClient.classify(error) == .timedOut)
        }

        releaseHello.signal()
        let readiness = try await longWaiter.value
        #expect(readiness == MeshDaemonReadiness(status: status, instanceID: "inst-shared"))
        let helloCount = server.recordedRequestLines.filter { $0 == "GET /v1/conn/hello HTTP/1.1" }.count
        #expect(helloCount == 1)
    }

    @Test("only fresh hello from the selected process proves a local upgrade")
    func incompatibleRestartRequiresFreshHelloFromTheSelectedPeer() async throws {
        let upgrade = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYConnError(
            code: .upgradeRequired, message: "upgrade netd", stage: .channel,
            upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
        ))
        let rejected = AsyncGate()
        let server = try RealUnixHTTPServer(script: [
            .respond(status: "412 Precondition Failed", instance: "old", body: upgrade),
            .respond(status: "200 OK", instance: "new", body: Self.helloBody(instance: "new")),
            .expectZeroBytesBeforeClose { count in
                #expect(count == 0)
                rejected.open()
            }
        ])
        defer { server.stop() }
        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
        #expect(try await client.verifyIncompatiblePeer(pid: getpid(), timeout: 2))
        #expect(try await !client.verifyIncompatiblePeer(pid: getpid(), timeout: 2))
        do {
            _ = try await client.verifyIncompatiblePeer(pid: getpid() + 1, timeout: 2)
            Issue.record("a different peer must not authorize a restart")
        } catch {
            #expect(MeshIPCClient.classify(error) == .peerRejected)
        }
        #expect(await rejected.wait(timeout: .seconds(2)))
        #expect(server.recordedRequestLines == Array(repeating: "GET /v1/conn/hello HTTP/1.1", count: 2))
    }

    @Test("real Unix peer verification accepts matching PID and rejects mismatch with zero bytes written")
    func realUnixPeerVerificationAcceptsAndRejectsWithZeroBytesWritten() async throws {
        let statusBody = try MeshJSON.makeEncoder().encode(MeshDaemonStatus(running: true, pid: Int(getpid())))
        let rejectedBytes = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let rejectedObserved = AsyncGate()

        let server = try RealUnixHTTPServer(script: [
            .respond(status: "200 OK", instance: "inst-peer", body: Self.helloBody(instance: "inst-peer")),
            .respond(status: "200 OK", instance: "inst-peer", body: statusBody),
            .respond(status: "200 OK", instance: "inst-peer", body: Data(#"{"ok":true}"#.utf8)),
            .expectZeroBytesBeforeClose { count in
                rejectedBytes.withLock { $0 = count }
                rejectedObserved.open()
            },
        ])
        defer { server.stop() }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
        _ = try await client.readiness(timeout: 2)

        let acceptedPIDs = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        try await client.restart(
            confirmedSessions: ["sess-1"],
            verifyingPeer: { pid in
                acceptedPIDs.withLock { $0.append(pid) }
                return pid == getpid()
            },
            timeout: 2
        )
        #expect(acceptedPIDs.withLock { $0 } == [getpid()])
        #expect(server.recordedBodies.last == Data(#"{"confirmedSessions":["sess-1"]}"#.utf8))

        let rejectedPIDs = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        do {
            try await client.restart(
                confirmedSessions: ["sess-2"],
                verifyingPeer: { pid in
                    rejectedPIDs.withLock { $0.append(pid) }
                    return false
                },
                timeout: 2
            )
            Issue.record("Expected peerRejected")
        } catch {
            #expect(error as? MeshIPCFailure == .peerRejected)
            #expect(MeshIPCClient.classify(error) == .peerRejected)
        }
        #expect(rejectedPIDs.withLock { $0 } == [getpid()])
        #expect(await rejectedObserved.wait(timeout: .seconds(2)))
        #expect(rejectedBytes.withLock { $0 } == 0)
    }

    @Test("428 replay re-verifies LOCAL_PEERPID before replaying, rejects changed peer with zero bytes, and never replays twice")
    func restart428ReplayReverifiesPeerAndBoundsReplayCount() async throws {
        let statusBody = try MeshJSON.makeEncoder().encode(MeshDaemonStatus(running: true, pid: Int(getpid())))
        let helloRequiredBody = Data(#"{"code":"helloRequired","message":"hello required","retryable":true,"stage":"channel"}"#.utf8)

        // Subcase A: 428 -> fresh hello -> peer verified again -> replay succeeds.
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-1", body: Self.helloBody(instance: "inst-1")),
                .respond(status: "200 OK", instance: "inst-1", body: statusBody),
                .respond(status: "428 Precondition Required", instance: "inst-2", body: helloRequiredBody),
                .respond(status: "200 OK", instance: "inst-2", body: Self.helloBody(instance: "inst-2")),
                .respond(status: "200 OK", instance: "inst-2", body: Data(#"{"ok":true}"#.utf8)),
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            _ = try await client.readiness(timeout: 2)

            let seenPIDs = OSAllocatedUnfairLock<[Int32]>(initialState: [])
            try await client.restart(
                confirmedSessions: [],
                verifyingPeer: { pid in
                    seenPIDs.withLock { $0.append(pid) }
                    return pid == getpid()
                },
                timeout: 2
            )
            #expect(seenPIDs.withLock { $0 } == [getpid(), getpid()])
            #expect(server.recordedRequestLines == [
                "GET /v1/conn/hello HTTP/1.1",
                "GET /v1/status HTTP/1.1",
                "POST /v1/restart HTTP/1.1",
                "GET /v1/conn/hello HTTP/1.1",
                "POST /v1/restart HTTP/1.1",
            ])
        }

        // Subcase B: 428 -> fresh hello -> peer rejected on replay -> throws peerRejected with zero bytes written on replay.
        do {
            let replayBytes = OSAllocatedUnfairLock<Int?>(initialState: nil)
            let replayObserved = AsyncGate()
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-1", body: Self.helloBody(instance: "inst-1")),
                .respond(status: "200 OK", instance: "inst-1", body: statusBody),
                .respond(status: "428 Precondition Required", instance: "inst-2", body: helloRequiredBody),
                .respond(status: "200 OK", instance: "inst-2", body: Self.helloBody(instance: "inst-2")),
                .expectZeroBytesBeforeClose { count in
                    replayBytes.withLock { $0 = count }
                    replayObserved.open()
                },
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            _ = try await client.readiness(timeout: 2)

            let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
            do {
                try await client.restart(
                    confirmedSessions: [],
                    verifyingPeer: { pid in
                        let n = attempts.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        return pid == getpid() && n == 1
                    },
                    timeout: 2
                )
                Issue.record("Expected peerRejected on 428 replay")
            } catch {
                #expect(error as? MeshIPCFailure == .peerRejected)
                #expect(MeshIPCClient.classify(error) == .peerRejected)
            }
            #expect(attempts.withLock { $0 } == 2)
            #expect(await replayObserved.wait(timeout: .seconds(2)))
            #expect(replayBytes.withLock { $0 } == 0)
        }

        // Subcase C: 428 -> fresh hello -> second 428 -> throws helloRequired without looping, classified fatal.
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-1", body: Self.helloBody(instance: "inst-1")),
                .respond(status: "200 OK", instance: "inst-1", body: statusBody),
                .respond(status: "428 Precondition Required", instance: "inst-2", body: helloRequiredBody),
                .respond(status: "200 OK", instance: "inst-2", body: Self.helloBody(instance: "inst-2")),
                .respond(status: "428 Precondition Required", instance: "inst-3", body: helloRequiredBody),
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            _ = try await client.readiness(timeout: 2)

            let checks = OSAllocatedUnfairLock<Int>(initialState: 0)
            do {
                try await client.restart(
                    confirmedSessions: [],
                    verifyingPeer: { pid in
                        checks.withLock { $0 += 1 }
                        return pid == getpid()
                    },
                    timeout: 2
                )
                Issue.record("Expected second 428 helloRequired to be thrown")
            } catch let error as AirTTYConnError {
                #expect(error.code == .helloRequired)
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
            #expect(checks.withLock { $0 } == 2)
            let restartRequests = server.recordedRequestLines.filter { $0 == "POST /v1/restart HTTP/1.1" }.count
            #expect(restartRequests == 2)
        }
    }

    @Test("strict transient vs fatal classification over real Unix sockets and error matrix")
    func strictTransientVsFatalClassification() async throws {
        // 1. ENOENT -> transient
        let missingPath = "/tmp/sm-b-enoent-\(UUID().uuidString.prefix(8)).sock"
        let missingClient = MeshIPCClient(socketPath: missingPath, stateDirectory: nil)
        do {
            _ = try await missingClient.readiness(timeout: 2)
            Issue.record("Expected ENOENT error")
        } catch {
            #expect(error as? MeshIPCError == .daemonUnavailable)
            #expect(MeshIPCClient.classify(error) == .transient)
        }

        // 2. ECONNREFUSED (bound socket file with closed listener) -> transient
        let stalePath = "/tmp/sm-b-stale-\(UUID().uuidString.prefix(8)).sock"
        let staleFD = try Self.bindUnixSocket(at: stalePath)
        Darwin.close(staleFD)
        defer { _ = Darwin.unlink(stalePath) }
        let staleClient = MeshIPCClient(socketPath: stalePath, stateDirectory: nil)
        do {
            _ = try await staleClient.readiness(timeout: 2)
            Issue.record("Expected ECONNREFUSED error")
        } catch {
            #expect(error as? MeshIPCError == .daemonUnavailable)
            #expect(MeshIPCClient.classify(error) == .transient)
        }

        // 3. EOF before response headers -> transient
        do {
            let server = try RealUnixHTTPServer(script: [.closeBeforeHeaders])
            defer { server.stop() }
            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            do {
                _ = try await client.readiness(timeout: 2)
                Issue.record("Expected pre-header EOF")
            } catch {
                #expect(error as? MeshIPCError == .daemonUnavailable)
                #expect(MeshIPCClient.classify(error) == .transient)
            }
        }

        // 4. ENOTDIR (<regular-file>/c.sock) -> fatal (NOT transient!)
        let regularFile = "/tmp/sm-b-file-\(UUID().uuidString.prefix(8))"
        #expect(FileManager.default.createFile(atPath: regularFile, contents: Data()))
        defer { try? FileManager.default.removeItem(atPath: regularFile) }
        let notDirClient = MeshIPCClient(socketPath: regularFile + "/c.sock", stateDirectory: nil)
        do {
            _ = try await notDirClient.readiness(timeout: 2)
            Issue.record("Expected ENOTDIR fatal error")
        } catch {
            #expect(MeshIPCClient.classify(error) == .fatal)
        }

        // 5. EOF AFTER response headers (truncated body) -> fatal (NOT transient!)
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-trunc", body: Self.helloBody(instance: "inst-trunc")),
                .truncateBody(status: "200 OK", instance: "inst-trunc", declaredLength: 200, partial: Data(#"{"running":true"#.utf8)),
            ])
            defer { server.stop() }
            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            do {
                _ = try await client.readiness(timeout: 2)
                Issue.record("Expected post-header EOF to fail fatally")
            } catch {
                #expect(error as? MeshIPCError == .malformedHTTPResponse)
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
        }

        // 6. HTTP 403 / 409 sessionsChanged / invalidSocketPath -> fatal
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-err", body: Self.helloBody(instance: "inst-err")),
                .respond(status: "403 Forbidden", instance: "inst-err", body: Data(#"{"error":"forbidden"}"#.utf8)),
                .respond(status: "409 Conflict", instance: "inst-err", body: Data(#"{"error":"changed","code":"sessionsChanged"}"#.utf8)),
            ])
            defer { server.stop() }
            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            do {
                _ = try await client.readiness(timeout: 2)
                Issue.record("Expected 403")
            } catch {
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
            do {
                try await client.restart(confirmedSessions: [], verifyingPeer: { $0 == getpid() }, timeout: 2)
                Issue.record("Expected 409 sessionsChanged")
            } catch {
                #expect(error as? MeshIPCError == .sessionsChanged)
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
        }

        // 7. Direct classify(_:) matrix
        #expect(MeshIPCClient.classify(CancellationError()) == nil)
        #expect(MeshIPCClient.classify(MeshIPCFailure.transient) == .transient)
        #expect(MeshIPCClient.classify(MeshIPCFailure.timedOut) == .timedOut)
        #expect(MeshIPCClient.classify(MeshIPCFailure.peerRejected) == .peerRejected)
        #expect(MeshIPCClient.classify(MeshIPCFailure.fatal) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.daemonUnavailable) == .transient)
        #expect(MeshIPCClient.classify(MeshIPCError.timedOut) == .timedOut)
        #expect(MeshIPCClient.classify(MeshIPCError.socketPermissionDenied) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.invalidSocketPath) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.peerUIDMismatch) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.malformedHTTPResponse) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.responseTooLarge) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.decodingFailed("bad")) == .fatal)
        #expect(MeshIPCClient.classify(MeshIPCError.sessionsChanged) == .fatal)
        #expect(MeshIPCClient.classify(POSIXError(.ENOENT)) == .transient)
        #expect(MeshIPCClient.classify(POSIXError(.ECONNREFUSED)) == .transient)
        #expect(MeshIPCClient.classify(POSIXError(.ETIMEDOUT)) == .timedOut)
        #expect(MeshIPCClient.classify(POSIXError(.EAGAIN)) == .timedOut)
        #expect(MeshIPCClient.classify(POSIXError(.ENOTDIR)) == .fatal)
        #expect(MeshIPCClient.classify(POSIXError(.ENOTSOCK)) == .fatal)
        #expect(MeshIPCClient.classify(POSIXError(.EACCES)) == .fatal)
        #expect(MeshIPCClient.classify(POSIXError(.ECONNRESET)) == .fatal)
        #expect(MeshIPCClient.classify(POSIXError(.EPIPE)) == .fatal)
        #expect(MeshIPCClient.classify(AirTTYHTTPPreHeaderFailure.eof) == .transient)
        #expect(MeshIPCClient.classify(AirTTYHTTPPreHeaderFailure.connectionReset) == .transient)
        #expect(MeshIPCClient.classify(AirTTYConnError(code: .timedOut, message: "t")) == .fatal)
        #expect(MeshIPCClient.classify(AirTTYConnError(code: .upgradeRequired, message: "u")) == .fatal)
        #expect(MeshIPCClient.classify(AirTTYConnError(code: .policyDenied, message: "p")) == .fatal)
    }

    @Test("post-200 instance-change verification hello 428 helloRequired never replays POST")
    func verificationHello428NeverReplaysExecutedPost() async throws {
        let statusBody = try MeshJSON.makeEncoder().encode(MeshDaemonStatus(running: true, pid: Int(getpid())))
        let helloRequiredBody = Data(#"{"code":"helloRequired","message":"hello required","retryable":true,"stage":"channel"}"#.utf8)

        // 1. Through MeshIPCClient: hello 428 preserves HTTP error source and sends POST only once.
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-1", body: Self.helloBody(instance: "inst-1")),
                .respond(status: "200 OK", instance: "inst-1", body: statusBody),
                .respond(status: "200 OK", instance: "inst-2", body: Data(#"{"ok":true}"#.utf8)),
                .respond(status: "428 Precondition Required", instance: "inst-2", body: helloRequiredBody),
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            _ = try await client.readiness(timeout: 2)

            do {
                try await client.restart(confirmedSessions: ["sess-1"], verifyingPeer: { $0 == getpid() }, timeout: 2)
                Issue.record("Expected verification hello 428 to fail without replaying POST")
            } catch {
                #expect((error as? AirTTYConnError)?.code == .helloRequired)
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
            #expect(server.recordedRequestLines == [
                "GET /v1/conn/hello HTTP/1.1",
                "GET /v1/status HTTP/1.1",
                "POST /v1/restart HTTP/1.1",
                "GET /v1/conn/hello HTTP/1.1",
            ])
        }

        // 2. Directly on AirTTYControlNegotiator (default mapHelloFailure throws AirTTYConnError.helloRequired):
        //    only business-request 428 produces the replay signal, never verification hello 428.
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "200 OK", instance: "inst-1", body: Self.helloBody(instance: "inst-1")),
                .respond(status: "200 OK", instance: "inst-2", body: Data(#"{"ok":true}"#.utf8)),
                .respond(status: "428 Precondition Required", instance: "inst-2", body: helloRequiredBody),
            ])
            defer { server.stop() }

            let negotiator = AirTTYControlNegotiator()
            let httpClient = AirTTYHTTPClient(transport: UnixSocketTransport(socketPath: server.socketPath, stateDirectory: nil))

            do {
                let response = try await negotiator.open(
                    client: httpClient, method: "POST", path: "/v1/restart", body: Data(#"{}"#.utf8), timeout: 2
                )
                response.close()
                Issue.record("Expected verification hello 428 AirTTYConnError without replay")
            } catch let error as AirTTYConnError {
                #expect(error.code == .helloRequired)
            }
            #expect(server.recordedRequestLines == [
                "GET /v1/conn/hello HTTP/1.1",
                "POST /v1/restart HTTP/1.1",
                "GET /v1/conn/hello HTTP/1.1",
            ])
        }
    }

    @Test("cancellation or deadline expiry during response decoding never delivers success")
    func cancellationOrTimeoutDuringDecodeNeverDeliversSuccess() async throws {
        let okBody = Data(#"{"ok":true}"#.utf8)
        let server = try RealUnixHTTPServer(script: [
            .respond(status: "200 OK", instance: "inst-decode", body: Self.helloBody(instance: "inst-decode")),
            .respond(status: "200 OK", instance: "inst-decode", body: okBody),
            .respond(status: "200 OK", instance: "inst-decode", body: okBody),
        ])
        defer { server.stop() }

        let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)

        // Subcase A: cancelled while decodeResponse is executing.
        do {
            let decodeEntered = AsyncGate()
            let releaseDecode = DispatchSemaphore(value: 0)
            defer { releaseDecode.signal() }

            let task = Task {
                try await DecodeHook.$onDecode.withValue({
                    decodeEntered.open()
                    _ = releaseDecode.wait(timeout: .now() + 5)
                }) {
                    let _: HookedOKResponse = try await client.request(
                        method: "GET",
                        path: "/v1/status",
                        body: Optional<MeshIPCClient.EmptyBody>.none,
                        timeout: 5
                    )
                }
            }

            #expect(await decodeEntered.wait(timeout: .seconds(2)))
            task.cancel()
            releaseDecode.signal()

            do {
                try await task.value
                Issue.record("Expected CancellationError when cancelled during decode")
            } catch {
                #expect(error is CancellationError)
                #expect(MeshIPCClient.classify(error) == nil)
            }
        }

        // Subcase B: whole-call deadline expires while decodeResponse is executing.
        do {
            let decodeEntered = OSAllocatedUnfairLock(initialState: false)
            do {
                try await DecodeHook.$onDecode.withValue({
                    decodeEntered.withLock { $0 = true }
                    Thread.sleep(forTimeInterval: 0.2)
                }) {
                    let _: HookedOKResponse = try await client.request(
                        method: "GET",
                        path: "/v1/status",
                        body: Optional<MeshIPCClient.EmptyBody>.none,
                        timeout: 0.12
                    )
                }
                Issue.record("Expected MeshIPCError.timedOut when deadline expires during decode")
            } catch {
                #expect(decodeEntered.withLock { $0 })
                #expect(error as? MeshIPCError == .timedOut)
                #expect(MeshIPCClient.classify(error) == .timedOut)
            }
        }
    }

    @Test("explicit HTTP hello errors preserve source and classify fatal, including JSON code timedOut")
    func explicitHelloHTTPErrorsClassifyFatalAndPreserveUpgradeAndProtocolErrors() async throws {
        // 1. Hello explicit HTTP 503 with JSON code "timedOut" is a protocol failure, distinct from a local timeout.
        do {
            let timedOutBody = Data(#"{"code":"timedOut","message":"upstream timed out","retryable":true,"stage":"channel"}"#.utf8)
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "503 Service Unavailable", instance: "inst-hello-err", body: timedOutBody),
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            do {
                _ = try await client.readiness(timeout: 2)
                Issue.record("Expected explicit HTTP hello error")
            } catch {
                #expect((error as? AirTTYConnError)?.code == .timedOut)
                #expect((error as? AirTTYConnError)?.message == "upstream timed out")
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
        }

        // 2. Hello 412 upgradeRequired preserves AirTTYConnError.upgradeRequired and classifies .fatal.
        do {
            let upgradeBody = try AirTTYConnectionJSON.makeEncoder().encode(AirTTYConnError(
                code: .upgradeRequired, message: "upgrade netd", stage: .channel,
                upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
            ))
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "412 Precondition Failed", instance: "inst-upgrade", body: upgradeBody),
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            do {
                _ = try await client.readiness(timeout: 2)
                Issue.record("Expected upgradeRequired")
            } catch let error as AirTTYConnError {
                #expect(error.code == .upgradeRequired)
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
        }

        // 3. Hello non-JSON 500 preserves AirTTYConnError protocol error and classifies .fatal.
        do {
            let server = try RealUnixHTTPServer(script: [
                .respond(status: "500 Internal Server Error", instance: "inst-proto", body: Data("plain failure".utf8)),
            ])
            defer { server.stop() }

            let client = MeshIPCClient(socketPath: server.socketPath, stateDirectory: nil)
            do {
                _ = try await client.readiness(timeout: 2)
                Issue.record("Expected protocol error")
            } catch let error as AirTTYConnError {
                #expect(error.code == .internal)
                #expect(MeshIPCClient.classify(error) == .fatal)
            }
        }
    }

    // MARK: - Helpers

    private static func helloBody(instance: String) -> Data {
        let caps = AirTTYProtocolHandshake.baseline.map { "\"\($0)\"" }.joined(separator: ",")
        let json = """
        {"protocol":{"protocolVersion":"\(AirTTYProtocolHandshake.local.protocolVersion)","minProtocolVersion":"\(AirTTYProtocolHandshake.local.minProtocolVersion)","clientKind":"netd","clientVersion":"test","capabilities":[\(caps)]},"instanceId":"\(instance)"}
        """
        return Data(json.utf8)
    }

    private static func bindUnixSocket(at path: String) throws -> Int32 {
        _ = Darwin.unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { bytes in
            bytes.copyBytes(from: Array(path.utf8) + [0])
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }
}

private enum DecodeHook {
    @TaskLocal static var onDecode: (@Sendable () -> Void)?
}

private struct HookedOKResponse: Decodable, Sendable {
    let ok: Bool

    private enum CodingKeys: String, CodingKey { case ok }

    init(from decoder: Decoder) throws {
        DecodeHook.onDecode?()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decode(Bool.self, forKey: .ok)
    }
}

private final class AsyncGate: Sendable {
    private struct State: Sendable {
        var opened = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        var cancelled: Set<UUID> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Bool, Never>] in
            guard !s.opened else { return [] }
            s.opened = true
            let all = Array(s.waiters.values)
            s.waiters.removeAll()
            s.cancelled.removeAll()
            return all
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    func wait(timeout: Duration) async -> Bool {
        if state.withLock({ $0.opened }) { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let id = UUID()
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let immediate: Bool? = self.state.withLock { s in
                            if s.opened { return true }
                            if s.cancelled.remove(id) != nil { return false }
                            s.waiters[id] = continuation
                            return nil
                        }
                        if let immediate { continuation.resume(returning: immediate) }
                    }
                } onCancel: {
                    let removed = self.state.withLock { s -> CheckedContinuation<Bool, Never>? in
                        if let existing = s.waiters.removeValue(forKey: id) { return existing }
                        if !s.opened { s.cancelled.insert(id) }
                        return nil
                    }
                    removed?.resume(returning: false)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                    return false
                } catch {
                    return false
                }
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

private final class RealUnixHTTPServer: Sendable {
    enum Step: Sendable {
        case respond(status: String, instance: String, body: Data)
        case gatedRespond(onRequestReceived: @Sendable () -> Void, gate: DispatchSemaphore, status: String, instance: String, body: Data)
        case closeBeforeHeaders
        case truncateBody(status: String, instance: String, declaredLength: Int, partial: Data)
        case holdUntilPeerCloses(onRequestReceived: @Sendable () -> Void, onPeerClosed: @Sendable () -> Void)
        case expectZeroBytesBeforeClose(@Sendable (Int) -> Void)
    }

    private struct State: Sendable {
        var steps: [Step]
        var stopped = false
        var requestLines: [String] = []
        var bodies: [Data] = []
        var activeFDs: Set<Int32> = []
    }

    let socketPath: String
    private let listenFD: Int32
    private let state: OSAllocatedUnfairLock<State>
    private let acceptQueue = DispatchQueue(label: "airtty.test.unix.accept")

    var recordedRequestLines: [String] { state.withLock { $0.requestLines } }
    var recordedBodies: [Data] { state.withLock { $0.bodies } }

    init(script: [Step]) throws {
        let path = "/tmp/sm-b-\(UUID().uuidString.prefix(8)).sock"
        _ = Darwin.unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { bytes in
            bytes.copyBytes(from: Array(path.utf8) + [0])
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            let code = errno
            Darwin.close(fd)
            _ = Darwin.unlink(path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.socketPath = path
        self.listenFD = fd
        self.state = OSAllocatedUnfairLock(initialState: State(steps: script))
        acceptQueue.async { [weak self] in self?.acceptLoop() }
    }

    deinit { stop() }

    func stop() {
        let (shouldCloseListen, fds) = state.withLock { s -> (Bool, [Int32]) in
            guard !s.stopped else { return (false, []) }
            s.stopped = true
            let all = Array(s.activeFDs)
            s.activeFDs.removeAll()
            return (true, all)
        }
        guard shouldCloseListen else { return }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fds {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func acceptLoop() {
        while !state.withLock({ $0.stopped }) {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            var yes: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let step: Step? = state.withLock { s in
                guard !s.stopped else { return nil }
                s.activeFDs.insert(clientFD)
                return s.steps.isEmpty ? nil : s.steps.removeFirst()
            }
            guard let step else {
                Darwin.close(clientFD)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer {
                    self?.state.withLock { _ = $0.activeFDs.remove(clientFD) }
                    Darwin.close(clientFD)
                }
                self?.handle(clientFD, step: step)
            }
        }
    }

    private func handle(_ fd: Int32, step: Step) {
        switch step {
        case .expectZeroBytesBeforeClose(let onObserved):
            var buf = [UInt8](repeating: 0, count: 1024)
            var total = 0
            while true {
                let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                total += n
            }
            onObserved(total)

        case .closeBeforeHeaders:
            _ = readHTTPRequest(fd)

        case .respond(let status, let instance, let body):
            guard readHTTPRequest(fd) else { return }
            sendResponse(fd, status: status, instance: instance, contentLength: body.count, body: body)

        case .gatedRespond(let onReceived, let gate, let status, let instance, let body):
            guard readHTTPRequest(fd) else { return }
            onReceived()
            _ = gate.wait(timeout: .now() + 5)
            sendResponse(fd, status: status, instance: instance, contentLength: body.count, body: body)

        case .truncateBody(let status, let instance, let declaredLength, let partial):
            guard readHTTPRequest(fd) else { return }
            sendResponse(fd, status: status, instance: instance, contentLength: declaredLength, body: partial)

        case .holdUntilPeerCloses(let onReceived, let onClosed):
            guard readHTTPRequest(fd) else {
                onClosed()
                return
            }
            onReceived()
            var buf = [UInt8](repeating: 0, count: 256)
            while true {
                let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
            }
            onClosed()
        }
    }

    private func readHTTPRequest(_ fd: Int32) -> Bool {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        var expectedTotal: Int?
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            raw.append(contentsOf: buf[0..<n])
            if expectedTotal == nil, let range = raw.range(of: sep) {
                let headerStr = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                let contentLength = headerStr.components(separatedBy: "\r\n").first {
                    $0.lowercased().hasPrefix("content-length:")
                }.flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                expectedTotal = range.upperBound + contentLength
            }
            if let expectedTotal, raw.count >= expectedTotal { break }
        }
        guard let range = raw.range(of: sep) else { return false }
        let headerText = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let body = Data(raw[range.upperBound...])
        state.withLock {
            $0.requestLines.append(firstLine)
            $0.bodies.append(body)
        }
        return true
    }

    private func sendResponse(_ fd: Int32, status: String, instance: String, contentLength: Int, body: Data) {
        let head = "HTTP/1.1 \(status)\r\nAirTTY-Instance: \(instance)\r\nContent-Type: application/json\r\nContent-Length: \(contentLength)\r\nConnection: close\r\n\r\n"
        var wire = Data(head.utf8)
        wire.append(body)
        wire.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < wire.count {
                let n = Darwin.send(fd, base.advanced(by: sent), wire.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
#endif
