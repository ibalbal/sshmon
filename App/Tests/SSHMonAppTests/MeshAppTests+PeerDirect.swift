import AppKit
import Darwin
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension MeshAppTests {

    @MainActor
    func testPeerSelfDirectTerminalLaunchesNetdAttachPTYInSwiftTerm() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-pty-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peerServer = ServerDefinition(
            name: "Studio Mac", host: "peer.local", port: 22, username: "",
            authentication: .agent, usesSSHConfig: false, peerNodeID: "node-studio-99", isPeerSelfHost: true
        )
        let sockPath = tempDir.appendingPathComponent("control.sock").path
        let previousBackend = SSHInProcessCoreRegistry.shared.backend
        defer { SSHInProcessCoreRegistry.shared.backend = previousBackend }

        #if SSHMON_MAS
        let mockBackend = PeerDirectInProcessMockBackend()
        SSHInProcessCoreRegistry.shared.backend = mockBackend
        let session = SSHTerminalSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            netdURLProvider: { nil }, meshControlSocketProvider: { nil }, ensureMeshDaemonReady: { true }
        )
        #else
        SSHInProcessCoreRegistry.shared.backend = nil
        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        if [ "$1" != "attach-pty" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ]; then
          printf 'BAD_ARGS:%s\\r\\n' "$*"
          exit 3
        fi
        printf 'MESH_DIRECT_PTY_READY:%s\\r\\n' "$5"
        IFS= read -r line
        printf 'PEER_ECHO:%s\\r\\n' "$line"
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)
        let session = SSHTerminalSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            netdURLProvider: { mockNetd }, meshControlSocketProvider: { sockPath }, ensureMeshDaemonReady: { true }
        )
        #endif
        defer { session.stop() }

        XCTAssertTrue(session.isPeerDirect)
        XCTAssertEqual(session.userLabel, "组网直连")

        session.start()
        for _ in 0..<80 {
            if session.status == .connected && terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(session.status, .connected)
        XCTAssertEqual(session.statusText, "直连终端")
        XCTAssertTrue(terminalText(session.terminal).contains("MESH_DIRECT_PTY_READY:node-studio-99"))
        #if SSHMON_MAS
        XCTAssertFalse(session.terminal.process.running, "MAS peer-direct PTY must run in-process without LocalProcess")
        XCTAssertEqual(mockBackend.lastOpenTerminalPeerNodeID, "node-studio-99")
        #endif

        session.terminal.send(source: session.terminal, data: Array("hello-mesh\r".utf8)[...])
        for _ in 0..<80 {
            if terminalText(session.terminal).contains("PEER_ECHO:hello-mesh") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(terminalText(session.terminal).contains("PEER_ECHO:hello-mesh"))
    }

    @MainActor
    func testPeerSelfDirectSFTPSessionLaunchesNetdAttachSFTPAndBrowsesDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-sftp-peer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let remoteSandbox = tempDir.appendingPathComponent("remote-home", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteSandbox, withIntermediateDirectories: true)
        try Data("hello-peer-sftp".utf8).write(to: remoteSandbox.appendingPathComponent("readme.txt"))

        let peerServer = ServerDefinition(
            name: "Studio Mac", host: "peer.local", port: 22, username: "",
            authentication: .agent, usesSSHConfig: false, peerNodeID: "node-studio-99", isPeerSelfHost: true
        )
        let sockPath = tempDir.appendingPathComponent("control.sock").path
        let previousBackend = SSHInProcessCoreRegistry.shared.backend
        defer { SSHInProcessCoreRegistry.shared.backend = previousBackend }

        #if SSHMON_MAS
        let mockBackend = PeerDirectInProcessMockBackend(sftpRootURL: remoteSandbox)
        SSHInProcessCoreRegistry.shared.backend = mockBackend
        let sftpSession = SSHSFTPSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            netdURLProvider: { nil }, meshControlSocketProvider: { nil }, ensureMeshDaemonReady: { true }
        )
        defer { sftpSession.stop() }

        XCTAssertTrue(sftpSession.isPeerDirect)
        sftpSession.activate()
        for _ in 0..<80 {
            if sftpSession.status == .connected && !sftpSession.isLoadingDirectory && !sftpSession.entries.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(sftpSession.status, .connected)
        XCTAssertEqual(sftpSession.statusText, "直连 SFTP 已连接")
        XCTAssertEqual(mockBackend.lastOpenSFTPPeerNodeID, "node-studio-99")
        XCTAssertTrue(sftpSession.entries.contains { $0.name == "readme.txt" })

        let created = await sftpSession.createFolder(named: "mesh-uploads")
        XCTAssertTrue(created)
        XCTAssertTrue(sftpSession.entries.contains { $0.name == "mesh-uploads" })

        // Verify MAS build fails cleanly without spawning external netd when in-process backend is unavailable.
        SSHInProcessCoreRegistry.shared.backend = nil
        let unavailableSession = SSHSFTPSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            netdURLProvider: { nil }, meshControlSocketProvider: { sockPath }, ensureMeshDaemonReady: { false }
        )
        defer { unavailableSession.stop() }
        unavailableSession.activate()
        for _ in 0..<40 where unavailableSession.status == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(unavailableSession.status, .failed)
        #else
        SSHInProcessCoreRegistry.shared.backend = nil
        let sftpCandidates = ["/usr/libexec/sftp-server", "/usr/lib/openssh/sftp-server", "/usr/lib/ssh/sftp-server"]
        guard let sftpServerPath = sftpCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("Local sftp-server binary not present on this host")
        }

        let mockNetd = tempDir.appendingPathComponent("sshmon-netd")
        let script = """
        #!/bin/sh
        if [ "$1" != "attach-sftp" ] || [ "$2" != "--control-socket" ] || [ "$4" != "--peer" ] || [ "$5" != "node-studio-99" ]; then
          printf 'BAD_SFTP_ARGS:%s\\n' "$*" >&2
          exit 3
        fi
        cd "\(remoteSandbox.path)" || exit 4
        exec "\(sftpServerPath)"
        """
        try Data(script.utf8).write(to: mockNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockNetd.path)

        let sftpSession = SSHSFTPSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            netdURLProvider: { mockNetd }, meshControlSocketProvider: { sockPath }, ensureMeshDaemonReady: { true }
        )
        defer { sftpSession.stop() }

        XCTAssertTrue(sftpSession.isPeerDirect)
        sftpSession.activate()
        for _ in 0..<80 {
            if sftpSession.status == .connected && !sftpSession.isLoadingDirectory && !sftpSession.entries.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(sftpSession.status, .connected)
        XCTAssertEqual(sftpSession.statusText, "直连 SFTP 已连接")
        XCTAssertTrue(sftpSession.entries.contains { $0.name == "readme.txt" })

        let created = await sftpSession.createFolder(named: "mesh-uploads")
        XCTAssertTrue(created)
        XCTAssertTrue(sftpSession.entries.contains { $0.name == "mesh-uploads" })

        let upgradedMarker = tempDir.appendingPathComponent("daemon-upgraded.flag")
        let staleAwareNetd = tempDir.appendingPathComponent("sshmon-netd-upgrade")
        let upgradeScript = """
        #!/bin/sh
        if [ ! -f "\(upgradedMarker.path)" ]; then
          printf 'sshmon-netd attach-sftp: bridge failed (HTTP 404): 404 page not found\\n' >&2
          exit 1
        fi
        cd "\(remoteSandbox.path)" || exit 4
        exec "\(sftpServerPath)"
        """
        try Data(upgradeScript.utf8).write(to: staleAwareNetd)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staleAwareNetd.path)

        var restartCalls = 0
        let recoverySession = SSHSFTPSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            netdURLProvider: { staleAwareNetd }, meshControlSocketProvider: { sockPath },
            ensureMeshDaemonReady: { true },
            restartMeshDaemon: {
                restartCalls += 1
                try? Data("0.7.1".utf8).write(to: upgradedMarker)
                return true
            }
        )
        defer { recoverySession.stop() }
        recoverySession.activate()
        for _ in 0..<80 {
            if recoverySession.status == .connected && !recoverySession.isLoadingDirectory && !recoverySession.entries.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(restartCalls, 1, "HTTP 404 from stale local sshmon-netd must auto-restart daemon once and retry")
        XCTAssertEqual(recoverySession.status, .connected)
        XCTAssertTrue(recoverySession.entries.contains { $0.name == "readme.txt" })
        #endif
    }
}

private final class PeerDirectInProcessMockBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let sftpRootURL: URL?
    private var terminalEvents: [InProcessTerminalReadEvent] = []
    private var inputBuffer = ""
    private var _lastOpenTerminalPeerNodeID: String?
    private var _lastOpenSFTPPeerNodeID: String?

    init(sftpRootURL: URL? = nil) { self.sftpRootURL = sftpRootURL }
    var lastOpenTerminalPeerNodeID: String? { lock.withLock { _lastOpenTerminalPeerNodeID } }
    var lastOpenSFTPPeerNodeID: String? { lock.withLock { _lastOpenSFTPPeerNodeID } }

    func initialize(stateDirectory: String) throws {}
    func meshCall(requestJSON: String) -> String { #"{"ok":true}"# }
    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }
    func startCollector(requestJSON: String) -> Int64 { 0 }
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String { #"{"state":"stopped"}"# }
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { false }
    func stopCollector(handle: Int64) {}
    func execScript(requestJSON: String) -> String { #"{"ok":false,"error":"unused"}"# }

    func openTerminal(requestJSON: String) -> Int64 {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        let peerID = obj["peerNodeId"] as? String ?? ""
        lock.withLock {
            _lastOpenTerminalPeerNodeID = peerID
            terminalEvents.append(.metaJSON(#"{"state":"connected"}"#))
            terminalEvents.append(.data(Array("MESH_DIRECT_PTY_READY:\(peerID)\r\n".utf8)))
        }
        return 301
    }

    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent {
        let next = lock.withLock { () -> InProcessTerminalReadEvent? in
            guard !terminalEvents.isEmpty else { return nil }
            return terminalEvents.removeFirst()
        }
        if let next { return next }
        Thread.sleep(forTimeInterval: 0.015)
        return .timeout
    }

    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 {
        let text = String(decoding: data, as: UTF8.self)
        lock.withLock {
            inputBuffer += text
            while let idx = inputBuffer.firstIndex(where: { $0 == "\r" || $0 == "\n" }) {
                let line = String(inputBuffer[..<idx])
                inputBuffer.removeSubrange(...idx)
                terminalEvents.append(.data(Array("PEER_ECHO:\(line)\r\n".utf8)))
            }
        }
        return Int32(data.count)
    }

    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 { 0 }
    func closeTerminal(handle: Int64) {}

    func openSFTPFD(requestJSON: String) throws -> Int32 {
        guard let rootURL = sftpRootURL else { throw InProcessSSHError.bridgeError("missing sftp root") }
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        lock.withLock { _lastOpenSFTPPeerNodeID = obj["peerNodeId"] as? String }
        var fds: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw InProcessSSHError.bridgeError("socketpair failed")
        }
        let serverFD = fds[1]
        DispatchQueue.global(qos: .userInitiated).async {
            Self.serveLocalDirectorySFTPv3(fd: serverFD, rootURL: rootURL)
        }
        return fds[0]
    }

    private static func serveLocalDirectorySFTPv3(fd: Int32, rootURL: URL) {
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        let rootPath = rootURL.path
        var dirHandles: [String: (path: String, sent: Bool)] = [:]
        var nextHandle = 1

        func readExact(_ count: Int) -> Data? {
            var buf = Data(count: count)
            var offset = 0
            while offset < count {
                let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: offset), count - offset) }
                if n <= 0 { return nil }
                offset += n
            }
            return buf
        }
        func writeAll(_ data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n <= 0 { return }
                    written += n
                }
            }
        }
        func sendStatus(_ reqID: UInt32, _ code: UInt32) {
            var w = SFTPBufferWriter()
            w.writeUInt32(reqID); w.writeUInt32(code); w.writeString(""); w.writeString("")
            writeAll(w.framedPacket(type: .status))
        }

        while let header = readExact(4) {
            let len = (UInt32(header[0]) << 24) | (UInt32(header[1]) << 16) | (UInt32(header[2]) << 8) | UInt32(header[3])
            guard len >= 1, let body = readExact(Int(len)) else { return }
            let type = body[0]
            let payload = body.dropFirst()
            var r = SFTPBufferReader(Data(payload))
            switch type {
            case SFTPPacketType.initialize.rawValue:
                var w = SFTPBufferWriter(); w.writeUInt32(3)
                writeAll(w.framedPacket(type: .version))
            case SFTPPacketType.realpath.rawValue:
                guard let reqID = try? r.readUInt32(), let rawPath = try? r.readString() else { return }
                let resolved = (rawPath == "." || rawPath.isEmpty) ? rootPath : SFTPPath.normalize(rawPath)
                var w = SFTPBufferWriter()
                w.writeUInt32(reqID); w.writeUInt32(1); w.writeString(resolved); w.writeString("")
                w.writeAttributes(SFTPFileAttributes(permissions: 0o040755))
                writeAll(w.framedPacket(type: .name))
            case 11: // SSH_FXP_OPENDIR
                guard let reqID = try? r.readUInt32(), let path = try? r.readString() else { return }
                let key = "d\(nextHandle)"; nextHandle += 1
                dirHandles[key] = (path, false)
                var w = SFTPBufferWriter(); w.writeUInt32(reqID); w.writeData(Data(key.utf8))
                writeAll(w.framedPacket(type: .handle))
            case 12: // SSH_FXP_READDIR
                guard let reqID = try? r.readUInt32(), let hData = try? r.readData() else { return }
                let key = String(decoding: hData, as: UTF8.self)
                guard var state = dirHandles[key], !state.sent else { sendStatus(reqID, SFTPError.statusEOF); continue }
                state.sent = true; dirHandles[key] = state
                let names = (try? FileManager.default.contentsOfDirectory(atPath: state.path)) ?? []
                if names.isEmpty { sendStatus(reqID, SFTPError.statusEOF); continue }
                var w = SFTPBufferWriter(); w.writeUInt32(reqID); w.writeUInt32(UInt32(names.count))
                for name in names {
                    let full = (state.path as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: full, isDirectory: &isDir)
                    let size = ((try? FileManager.default.attributesOfItem(atPath: full)[.size] as? NSNumber)?.uint64Value) ?? 0
                    w.writeString(name); w.writeString("")
                    w.writeAttributes(SFTPFileAttributes(size: size, permissions: isDir.boolValue ? 0o040755 : 0o100644))
                }
                writeAll(w.framedPacket(type: .name))
            case SFTPPacketType.close.rawValue:
                guard let reqID = try? r.readUInt32(), let hData = try? r.readData() else { return }
                dirHandles.removeValue(forKey: String(decoding: hData, as: UTF8.self))
                sendStatus(reqID, SFTPError.statusOK)
            case SFTPPacketType.mkdir.rawValue:
                guard let reqID = try? r.readUInt32(), let path = try? r.readString() else { return }
                do {
                    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                    sendStatus(reqID, SFTPError.statusOK)
                } catch {
                    sendStatus(reqID, SFTPError.statusFailure)
                }
            case SFTPPacketType.stat.rawValue, SFTPPacketType.lstat.rawValue:
                guard let reqID = try? r.readUInt32(), let path = try? r.readString() else { return }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
                    sendStatus(reqID, SFTPError.statusNoSuchFile); continue
                }
                let size = ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value) ?? 0
                var w = SFTPBufferWriter(); w.writeUInt32(reqID)
                w.writeAttributes(SFTPFileAttributes(size: size, permissions: isDir.boolValue ? 0o040755 : 0o100644))
                writeAll(w.framedPacket(type: .attrs))
            default:
                if let reqID = try? r.readUInt32() { sendStatus(reqID, SFTPError.statusOK) }
            }
        }
    }
}
