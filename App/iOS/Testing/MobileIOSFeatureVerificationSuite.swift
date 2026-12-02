#if DEBUG
import Darwin
import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

/// Self-contained iOS Simulator & Device verification suite exercising every architectural upgrade
/// against real UIKit, CoreText, SwiftTerm, and POSIX socketpair primitives.
@MainActor
public enum MobileIOSFeatureVerificationSuite {
    public struct Report: Sendable {
        public let passed: Int
        public let failed: [String]
        public var allPassed: Bool { failed.isEmpty }
    }

    private final class SentBytesRecorder: MobileTerminalViewDelegate {
        var chunks: [[UInt8]] = []
        var multilinePasteRequests: [(String, Int)] = []

        var flattenedBytes: [UInt8] { chunks.flatMap { $0 } }
        func reset() { chunks.removeAll(); multilinePasteRequests.removeAll() }

        func mobileTerminalSend(source: MobileTerminalView, data: Data) {
            chunks.append(Array(data))
        }
        func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) {}
        func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) {
            multilinePasteRequests.append((text, lineCount))
        }
    }

    public static func runAll() async -> Report {
        var passed = 0
        var failures: [String] = []

        func check(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                passed += 1
                print("[IOS-TEST PASS] \(name)")
            } catch {
                failures.append("\(name): \(error)")
                print("[IOS-TEST FAIL] \(name): \(error)")
            }
        }

        func checkAsync(_ name: String, _ body: () async throws -> Void) async {
            do {
                try await body()
                passed += 1
                print("[IOS-TEST PASS] \(name)")
            } catch {
                failures.append("\(name): \(error)")
                print("[IOS-TEST FAIL] \(name): \(error)")
            }
        }

        check("1. CoreText Row-Cache Hits & CJK/Procedural Glyph Rendering") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 420, height: 320))
            tv.layoutSubviews()
            tv.feedText("\u{001B}[32m╭──────────────╮\u{001B}[0m \u{E0B0} \u{E0A0} main\r\n")
            tv.feedText("│ 中文渲染测试 │ ▁▂▃▅▇█ ⠋⠙⠹\r\n")
            tv.feedText("╰──────────────╯ deploy@prod-01\r\n")

            tv.rowShaper.resetStats()
            let renderer = UIGraphicsImageRenderer(bounds: tv.bounds)
            _ = renderer.image { ctx in tv.layer.render(in: ctx.cgContext) }
            let firstPassMisses = tv.rowShaper.cacheMisses
            guard firstPassMisses > 0 else {
                throw TestFailure("Expected initial shaping misses > 0")
            }

            // Second render without buffer mutation must hit 100% row cache (0 new misses)
            let beforeSecondMisses = tv.rowShaper.cacheMisses
            let beforeSecondHits = tv.rowShaper.cacheHits
            _ = renderer.image { ctx in tv.layer.render(in: ctx.cgContext) }
            guard tv.rowShaper.cacheMisses == beforeSecondMisses,
                  tv.rowShaper.cacheHits >= beforeSecondHits + UInt64(tv.terminal.rows) else {
                throw TestFailure("Row cache did not hit cleanly: misses \(beforeSecondMisses)->\(tv.rowShaper.cacheMisses), hits \(beforeSecondHits)->\(tv.rowShaper.cacheHits)")
            }
        }

        check("2. DECSET 2026 Synchronized Output Frame Gating") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 360, height: 240))
            tv.layoutSubviews()
            tv.feedText("BASELINE")
            guard tv.visibleScreenText().contains("BASELINE") else {
                throw TestFailure("Missing baseline screen content")
            }

            // Start DECSET 2026 sync frame and write partial destructive screen erase + text
            tv.feedText("\u{001B}[?2026h\u{001B}[2J\u{001B}[HPATIAL_TEAR")
            guard tv.terminal.isSynchronizedOutputActive,
                  tv.pendingSynchronizedFrameCommit,
                  tv.suppressedTornFramesCount >= 1 else {
                throw TestFailure("DECSET 2026 active flag or suppressed torn frame counter not set")
            }
            // Frozen displayBuffer must still expose BASELINE while sync batch is open!
            guard tv.visibleScreenText().contains("BASELINE"),
                  !tv.visibleScreenText().contains("PATIAL_TEAR") else {
                throw TestFailure("DECSET 2026 leaked torn intermediate frame into displayBuffer")
            }

            // Close DECSET 2026 sync batch -> atomic commit!
            tv.feedText("_ATOMIC_OK\u{001B}[?2026l")
            guard !tv.terminal.isSynchronizedOutputActive,
                  !tv.pendingSynchronizedFrameCommit,
                  tv.visibleScreenText().contains("PATIAL_TEAR_ATOMIC_OK") else {
                throw TestFailure("DECSET 2026 failed to commit atomic frame on CSI ? 2026 l")
            }
        }

        check("3. 120Hz Sub-Row Scroll Physics & TabView(.page) Gesture Decoupling") {
            let parentScroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
            parentScroll.addSubview(tv)
            tv.layoutSubviews()

            for i in 1...80 {
                tv.feedText("line-\(i)\r\n")
            }
            let moved = tv.scrollByPixelDelta(30.5)
            guard moved, tv.terminal.buffer.yDisp < tv.terminal.buffer.yBase else {
                throw TestFailure("scrollByPixelDelta did not scroll into history")
            }

            guard let termPan = tv.gestureRecognizers?.first(where: { $0 is UIPanGestureRecognizer }),
                  tv.gestureRecognizer(termPan, shouldBeRequiredToFailBy: parentScroll.panGestureRecognizer) else {
                throw TestFailure("Terminal pan gesture failed to preempt ancestor UIScrollView pan")
            }
        }

        check("4. UITextInput CJK Marked-Text Preedit, Modifiers & Kitty Shift+Enter") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
            let recorder = SentBytesRecorder()
            tv.mobileDelegate = recorder

            tv.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
            guard tv.markedTextRange != nil, recorder.flattenedBytes.isEmpty else {
                throw TestFailure("Marked text preedit prematurely emitted wire bytes")
            }
            tv.insertText("你好")
            guard tv.markedTextRange == nil,
                  recorder.flattenedBytes == Array("你好".utf8) else {
                throw TestFailure("Committed CJK text mismatch: \(recorder.flattenedBytes)")
            }

            recorder.reset()
            tv.sendSpecialKey(.shiftEnter)
            guard recorder.flattenedBytes == Array("\u{001B}[13;2u".utf8) else {
                throw TestFailure("Shift+Enter did not emit Kitty CSI 13;2u")
            }

            recorder.reset()
            tv.ctrlModifierState.registerTap(doubleTap: false)
            tv.insertText("c")
            guard recorder.flattenedBytes == [0x03], !tv.ctrlModifierState.isActive else {
                throw TestFailure("Latched Ctrl+c failed to emit 0x03 and auto-release")
            }

            recorder.reset()
            tv.altModifierState.registerTap(doubleTap: false)
            tv.insertText("b")
            guard recorder.flattenedBytes == [0x1B, 0x62], !tv.altModifierState.isActive else {
                throw TestFailure("Latched Alt+b failed to emit ESC b")
            }
        }

        check("5. Bracketed-Paste Breakout Sanitizer & Multiline Preview Gate") {
            let malicious = "echo ok\u{001B}[201~\nrm -rf /\u{001B}[200~\u{009B}201~\0"
            let inspected = MobileTerminalPasteSanitizer.inspect(malicious)
            guard inspected.isMultiline,
                  inspected.strippedDangerousControls,
                  !inspected.sanitizedText.contains("\u{001B}"),
                  !inspected.sanitizedText.contains("\u{009B}"),
                  !inspected.sanitizedText.contains("\0") else {
                throw TestFailure("Paste sanitizer failed to strip breakout sequences")
            }

            let wire = MobileTerminalPasteSanitizer.makeWirePayload(for: malicious, bracketedPasteMode: true)
            let prefix = Array("\u{001B}[200~".utf8)
            let suffix = Array("\u{001B}[201~".utf8)
            guard wire.starts(with: prefix), wire.suffix(suffix.count).elementsEqual(suffix) else {
                throw TestFailure("Missing outer bracketed paste markers")
            }
            let inner = Array(wire.dropFirst(prefix.count).dropLast(suffix.count))
            guard !inner.contains(0x1B), !inner.contains(0x9B), !inner.contains(0x00) else {
                throw TestFailure("Inner bracketed paste body still contained ESC/CSI/NUL bytes!")
            }
        }

        check("6. Accessory Trackpad Scrubbing, Customizable Slots & Parameterized Snippets") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
            let recorder = SentBytesRecorder()
            tv.mobileDelegate = recorder
            guard let bar = tv.accessoryToolbar else { throw TestFailure("Missing accessoryToolbar") }

            let delta = bar.applyTrackpadScrubDelta(dx: 39.5, dy: 0)
            guard delta.horizontalSteps == 3, recorder.chunks.count == 3 else {
                throw TestFailure("Trackpad scrub expected 3 horizontal steps, got \(delta)")
            }

            let snippet = MobileSnippetEntry(
                title: "Logs",
                commandTemplate: "docker logs --tail {{lines:50}} {{svc}}"
            )
            guard snippet.variables.count == 2,
                  snippet.render(values: ["svc": "api"]) == "docker logs --tail 50 api" else {
                throw TestFailure("Snippet variable extraction/rendering failed")
            }
        }

        check("7. Scrollback Multi-Match Search & Font Range 9...24pt") {
            let tv = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 260))
            tv.layoutSubviews()
            tv.feedText("alpha WARN_TOKEN one\r\nbeta WARN_TOKEN two\r\ngamma WARN_TOKEN three\r\n")
            let initial = tv.updateSearch(query: "WARN_TOKEN")
            guard initial.total == 3, initial.current == 3 else {
                throw TestFailure("Expected 3/3 search matches, got \(initial)")
            }
            let prev = tv.findPreviousSearchMatch()
            guard prev.current == 2, prev.total == 3 else {
                throw TestFailure("Expected 2/3 after findPreviousSearchMatch, got \(prev)")
            }
            guard MobileTerminalFontStore.minSize == 9.0, MobileTerminalFontStore.maxSize == 24.0 else {
                throw TestFailure("Font range must be 9...24pt")
            }
        }

        check("8. 12h Persistent PTY Reattach State, Live Link Badges & AI CLI Detector") {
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

        await checkAsync("9. Native SFTP v3 + limits@openssh.com + .sshmon-part Resume over POSIX socketpair") {
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw TestFailure("socketpair failed")
            }
            let serverFD = fds[0]
            let clientFD = fds[1]

            let payloadBytes = Data("Hello from SFTP resumable stream on iOS!\n".utf8)
            let serverTask = Task.detached {
                defer { _ = Darwin.close(serverFD) }
                func readN(_ n: Int) -> Data? {
                    var b = Data(count: n)
                    let ok = b.withUnsafeMutableBytes { ptr -> Bool in
                        guard let base = ptr.baseAddress else { return false }
                        var off = 0
                        while off < n {
                            let r = Darwin.read(serverFD, base.advanced(by: off), n - off)
                            if r <= 0 { return false }
                            off += r
                        }
                        return true
                    }
                    return ok ? b : nil
                }
                func sendPkt(_ type: UInt8, _ body: Data) {
                    var p = Data()
                    var len = UInt32(1 + body.count).bigEndian
                    withUnsafeBytes(of: &len) { p.append(contentsOf: $0) }
                    p.append(type)
                    p.append(body)
                    _ = p.withUnsafeBytes { ptr in
                        Darwin.write(serverFD, ptr.baseAddress!, p.count)
                    }
                }
                func u32(_ v: UInt32) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 4) }
                func u64(_ v: UInt64) -> Data { var b = v.bigEndian; return Data(bytes: &b, count: 8) }
                func str(_ s: String) -> Data { let d = Data(s.utf8); return u32(UInt32(d.count)) + d }

                while let hdr = readN(4) {
                    let len = (Int(hdr[0]) << 24) | (Int(hdr[1]) << 16) | (Int(hdr[2]) << 8) | Int(hdr[3])
                    guard let pkt = readN(len), !pkt.isEmpty else { break }
                    let kind = pkt[0]
                    let reqID: UInt32 = pkt.count >= 5
                        ? ((UInt32(pkt[1]) << 24) | (UInt32(pkt[2]) << 16) | (UInt32(pkt[3]) << 8) | UInt32(pkt[4]))
                        : 0
                    switch kind {
                    case 1: // INIT -> VERSION 3 + limits@openssh.com
                        sendPkt(2, u32(3) + str("limits@openssh.com") + str("1"))
                    case 200: // EXTENDED limits@openssh.com -> EXTENDED_REPLY (256 KiB)
                        sendPkt(201, u32(reqID) + u64(262_144) + u64(262_144) + u64(262_144) + u64(64))
                    case 16: // REALPATH -> NAME "/var/log"
                        sendPkt(104, u32(reqID) + u32(1) + str("/var/log") + str("/var/log") + u32(0))
                    case 3: // OPEN -> HANDLE
                        sendPkt(102, u32(reqID) + str("fh1"))
                    case 5: // READ (reqID + handle + offset + len)
                        // handle is 4B len ("fh1" = 3B) => offset starts at 1 + 4 + 4 + 3 = 12
                        let offHi = (UInt64(pkt[12]) << 24) | (UInt64(pkt[13]) << 16) | (UInt64(pkt[14]) << 8) | UInt64(pkt[15])
                        let offLo = (UInt64(pkt[16]) << 24) | (UInt64(pkt[17]) << 16) | (UInt64(pkt[18]) << 8) | UInt64(pkt[19])
                        let off = Int((offHi << 32) | offLo)
                        if off >= payloadBytes.count {
                            sendPkt(101, u32(reqID) + u32(1) + str("EOF") + str(""))
                        } else {
                            let slice = payloadBytes.subdata(in: off..<payloadBytes.count)
                            sendPkt(103, u32(reqID) + u32(UInt32(slice.count)) + slice)
                        }
                    case 4: // CLOSE -> STATUS OK
                        sendPkt(101, u32(reqID) + u32(0) + str("") + str(""))
                    default:
                        sendPkt(101, u32(reqID) + u32(0) + str("") + str(""))
                    }
                }
            }

            let client = try await MobileSFTPFDClient.connect(socketFD: clientFD)
            let maxRead = await client.maxReadChunkBytes
            guard maxRead == 262_144 else {
                throw TestFailure("Expected negotiated 256KiB read chunk, got \(maxRead)")
            }
            let home = try await client.realPath(".")
            guard home == "/var/log" else {
                throw TestFailure("Unexpected realPath: \(home)")
            }

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sftp-unit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let destURL = tempDir.appendingPathComponent("app.log")
            let partURL = tempDir.appendingPathComponent(".app.log.sshmon-part")
            // Seed first 10 bytes into `.sshmon-part` to verify byte-offset resume!
            try payloadBytes.prefix(10).write(to: partURL)

            try await client.downloadFile(remotePath: "/var/log/app.log", expectedSize: UInt64(payloadBytes.count), localURL: destURL)
            let downloaded = try Data(contentsOf: destURL)
            try? FileManager.default.removeItem(at: tempDir)
            await client.close()
            _ = await serverTask.value

            guard downloaded == payloadBytes else {
                throw TestFailure("Resumed SFTP download mismatch")
            }
        }

        return Report(passed: passed, failed: failures)
    }

    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
#endif
