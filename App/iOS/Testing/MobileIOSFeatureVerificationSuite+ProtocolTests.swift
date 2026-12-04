#if DEBUG
import Darwin
import Foundation
import SSHMonCore

extension MobileIOSFeatureVerificationSuite {
    static func runProtocolAndLifecycleChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("8. 12h Persistent PTY Reattach State, Resumed-False Reset, Live Link Badges & AI CLI Detector") {
            let sess = MobileTerminalSessionController.makePreviewSession(
                title: "mac-studio",
                transport: .meshPeer,
                phase: .connecting
            )
            let initialSID = sess.ptySessionID
            guard initialSID.hasPrefix("mpty-") else {
                throw TestFailure("Expected initial Mesh PTY session ID")
            }

            sess.injectTestMeta(state: "connected", linkType: "relay", ptySessionID: initialSID, resumed: false, receivedBytes: 2048)
            guard sess.linkDisplayBadge == "中继", sess.receivedBytes == 2048 else {
                throw TestFailure("Relay link state or receivedBytes not tracked")
            }

            sess.injectTestMeta(state: "link_changed", linkType: "direct", ptySessionID: initialSID, resumed: true, receivedBytes: 6144)
            guard sess.linkDisplayBadge == "P2P 直连", sess.isResumedPersistentPTY, sess.receivedBytes == 6144, sess.ptySessionID == initialSID else {
                throw TestFailure("link_changed failed to update live badge or preserve ptySessionID")
            }

            // Remote peer restarted or 12h TTL expired (`resumed == false`, `receivedBytes == 0`): must reset stale offset!
            sess.injectTestMeta(state: "connected", linkType: "direct", ptySessionID: initialSID, resumed: false, receivedBytes: 0)
            guard sess.receivedBytes == 0, !sess.isResumedPersistentPTY else {
                throw TestFailure("Expected receivedBytes reset to 0 when resumed == false, got \(sess.receivedBytes)")
            }

            // Advance watermark again, then rotate `ptySessionId` and verify unconditional adoption
            sess.injectTestMeta(state: "link_changed", linkType: "direct", ptySessionID: initialSID, resumed: true, receivedBytes: 4096)
            sess.injectTestMeta(state: "connected", linkType: "relay", ptySessionID: "mpty-freshpeer", resumed: true, receivedBytes: 128)
            guard sess.ptySessionID == "mpty-freshpeer", sess.receivedBytes == 128 else {
                throw TestFailure("Expected new ptySessionID to reset/adopt receivedBytes=128, got \(sess.receivedBytes)")
            }

            let approvalProbe = MobileAICLIActivityDetector.analyzeViewport(
                text: "Vite ready at http://localhost:5173/\nDo you want to proceed?\n❯ 1. Yes\n  2. No"
            )
            guard approvalProbe.activity.isWaitingApproval, approvalProbe.detectedLocalhostPort == 5173 else {
                throw TestFailure("AI approval / localhost port detection failed: \(approvalProbe)")
            }

            let idlePolicy = MobileMeshHibernationPolicy(
                hasLoggedInMeshBundle: true,
                activeMeshTerminalCount: 0,
                activeMeshDemandTokens: 0,
                isMeshSettingsVisible: false
            )
            let activePolicy = MobileMeshHibernationPolicy(
                hasLoggedInMeshBundle: true,
                activeMeshTerminalCount: 1,
                activeMeshDemandTokens: 0,
                isMeshSettingsVisible: false
            )
            guard idlePolicy.shouldHibernate && !activePolicy.shouldHibernate && activePolicy.requiresAwakeMesh else {
                throw TestFailure("On-demand Mesh hibernation policy mismatch")
            }
        }

        await checkAsync("9. Native SFTP v3 + limits@openssh.com + Pipelined READ + .sshmon-part Resume") {
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw TestFailure("socketpair failed")
            }
            let serverFD = fds[0]
            let clientFD = fds[1]

            // 600 KiB deterministic multi-chunk payload (> 2 x 256 KiB negotiated chunks)
            let payloadBytes: Data = {
                var buf = Data(count: 600_000)
                for idx in 0..<buf.count {
                    buf[idx] = UInt8((idx * 31 + 7) & 0xFF)
                }
                return buf
            }()

            let serverTask = Task.detached { [payloadBytes] in
                defer { _ = Darwin.close(serverFD) }
                while let (kind, reqID, pkt) = Self.readMockSFTPPacket(fd: serverFD) {
                    switch kind {
                    case 1:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 2, body: Self.u32(3) + Self.str("limits@openssh.com") + Self.str("1"))
                    case 200:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 201, body: Self.u32(reqID) + Self.u64(262_144) + Self.u64(262_144) + Self.u64(262_144) + Self.u64(64))
                    case 16:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 104, body: Self.u32(reqID) + Self.u32(1) + Self.str("/var/log") + Self.str("/var/log") + Self.u32(0))
                    case 3:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 102, body: Self.u32(reqID) + Self.str("fh1"))
                    case 5:
                        let off = Self.parseReadOffset(pkt)
                        let askLen = Self.parseReadLength(pkt)
                        if off >= payloadBytes.count {
                            Self.sendMockSFTPPacket(fd: serverFD, type: 101, body: Self.u32(reqID) + Self.u32(1) + Self.str("EOF") + Self.str(""))
                        } else {
                            let end = min(payloadBytes.count, off + askLen)
                            let slice = payloadBytes.subdata(in: off..<end)
                            Self.sendMockSFTPPacket(fd: serverFD, type: 103, body: Self.u32(reqID) + Self.u32(UInt32(slice.count)) + slice)
                        }
                    default:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 101, body: Self.u32(reqID) + Self.u32(0) + Self.str("") + Self.str(""))
                    }
                }
            }

            let client = try await MobileSFTPFDClient.connect(socketFD: clientFD)
            guard client.maxReadChunkBytes == 262_144 else {
                throw TestFailure("Expected negotiated 256KiB read chunk, got \(client.maxReadChunkBytes)")
            }
            let home = try await client.realPath(".")
            guard home == "/var/log" else {
                throw TestFailure("Unexpected realPath: \(home)")
            }

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-unit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let destURL = tempDir.appendingPathComponent("app.bin")
            let partURL = tempDir.appendingPathComponent(".app.bin.sshmon-part")
            try payloadBytes.prefix(1024).write(to: partURL)

            try await client.downloadFile(remotePath: "/var/log/app.bin", expectedSize: UInt64(payloadBytes.count), localURL: destURL)
            let downloaded = try Data(contentsOf: destURL)
            try? FileManager.default.removeItem(at: tempDir)
            client.close()
            _ = await serverTask.value

            guard downloaded == payloadBytes else {
                throw TestFailure("Resumed pipelined SFTP download mismatch (\(downloaded.count) vs \(payloadBytes.count))")
            }
        }

        await checkAsync("10. MobileSFTPFDClient nonisolated close() unblocks stalled downloadFile < 200ms") {
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw TestFailure("socketpair failed")
            }
            let serverFD = fds[0]
            let clientFD = fds[1]

            let serverTask = Task.detached {
                while let (kind, reqID, _) = Self.readMockSFTPPacket(fd: serverFD) {
                    switch kind {
                    case 1:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 2, body: Self.u32(3))
                    case 3:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 102, body: Self.u32(reqID) + Self.str("fh1"))
                    case 5:
                        // Intentionally stall without replying; loop exits as soon as client shuts down its FD!
                        continue
                    default:
                        Self.sendMockSFTPPacket(fd: serverFD, type: 101, body: Self.u32(reqID) + Self.u32(0) + Self.str("") + Self.str(""))
                    }
                }
                _ = Darwin.close(serverFD)
            }

            let client = try await MobileSFTPFDClient.connect(socketFD: clientFD)
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-stall-\(UUID().uuidString)")
            let destURL = tempDir.appendingPathComponent("stalled.bin")
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let stalledDownload = Task {
                try await client.downloadFile(remotePath: "/stalled.bin", expectedSize: 65_536, localURL: destURL)
            }

            // Let `stalledDownload` enter `Darwin.read` on `ioQueue`
            try? await Task.sleep(for: .milliseconds(35))

            let start = ContinuousClock.now
            client.close()
            let outcome = await stalledDownload.result
            let elapsed = ContinuousClock.now - start
            _ = await serverTask.value

            if case .success = outcome {
                throw TestFailure("Expected stalled downloadFile to throw SFTPError.disconnected after close()")
            }
            guard elapsed < .milliseconds(200) else {
                throw TestFailure("client.close() took \(elapsed) to unblock stalled downloadFile (exceeds 200ms)")
            }
        }
    }

    nonisolated static func readMockSFTPPacket(fd: Int32) -> (UInt8, UInt32, Data)? {
        func readN(_ n: Int) -> Data? {
            var b = Data(count: n)
            let ok = b.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress else { return false }
                var off = 0
                while off < n {
                    let r = Darwin.read(fd, base.advanced(by: off), n - off)
                    if r <= 0 { return false }
                    off += r
                }
                return true
            }
            return ok ? b : nil
        }
        guard let hdr = readN(4) else { return nil }
        let len = (Int(hdr[0]) << 24) | (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
        guard len >= 1, let pkt = readN(len) else { return nil }
        let reqID: UInt32 = pkt.count >= 5
            ? ((UInt32(pkt[1]) << 24) | (UInt32(pkt[2]) << 16) | (UInt32(pkt[3]) << 8) | UInt32(pkt[4]))
            : 0
        return (pkt[0], reqID, pkt)
    }

    nonisolated static func sendMockSFTPPacket(fd: Int32, type: UInt8, body: Data) {
        var p = Data()
        var len = UInt32(1 + body.count).bigEndian
        withUnsafeBytes(of: &len) { p.append(contentsOf: $0) }
        p.append(type)
        p.append(body)
        _ = p.withUnsafeBytes { ptr in
            Darwin.write(fd, ptr.baseAddress!, p.count)
        }
    }

    nonisolated static func parseReadOffset(_ pkt: Data) -> Int {
        let offHi = (UInt64(pkt[12]) << 24) | (UInt64(pkt[13]) << 16) | (UInt64(pkt[14]) << 8) | UInt64(pkt[15])
        let offLo = (UInt64(pkt[16]) << 24) | (UInt64(pkt[17]) << 16) | (UInt64(pkt[18]) << 8) | UInt64(pkt[19])
        return Int((offHi << 32) | offLo)
    }

    nonisolated static func parseReadLength(_ pkt: Data) -> Int {
        Int((UInt32(pkt[20]) << 24) | (UInt32(pkt[21]) << 16) | (UInt32(pkt[22]) << 8) | UInt32(pkt[23]))
    }

    nonisolated static func u32(_ v: UInt32) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 4) }
    nonisolated static func u64(_ v: UInt64) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 8) }
    nonisolated static func str(_ s: String) -> Data { let d = Data(s.utf8); return u32(UInt32(d.count)) + d }
}
#endif
