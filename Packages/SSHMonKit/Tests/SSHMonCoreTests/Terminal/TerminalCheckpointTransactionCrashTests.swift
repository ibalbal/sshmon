#if os(macOS) && DEBUG
import CryptoKit
import Darwin
import Foundation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointTransactionCrashTests: XCTestCase {
    private func snapshot(_ id: UUID, _ pty: String, _ title: String, rows: Int = 1) throws -> TerminalCheckpoint {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 1000))
        let data = (1...rows).map { "\(title)-\($0) \(UUID().uuidString)\r\n" }.joined()
        var remaining = Array(data.utf8)[...]
        while !remaining.isEmpty {
            let used = guardState.feed(remaining, budget: TerminalParseBudget())
            guard used > 0 else { throw POSIXError(.EINVAL) }
            remaining = remaining.dropFirst(used)
        }
        _ = guardState.drainEvents()
        return TerminalCheckpoint(sessionID: id, ptySessionID: pty, streamOffset: UInt64(data.utf8.count),
            shellGeneration: 1, accountID: "r4", hostNodeID: "local", cols: 80, rows: 24,
            state: try guardState.serializeState(), title: title, workingDirectory: nil,
            savedAt: Date(timeIntervalSince1970: 1700000000))
    }

    private func bytes(_ value: TerminalCheckpoint) throws -> Data { try value.header() + value.state }

    private func inventory(_ root: URL) throws -> [String] {
        let fm = FileManager.default
        return try fm.subpathsOfDirectory(atPath: root.path).sorted().map { path in
            let url = root.appendingPathComponent(path)
            guard TerminalCheckpointStore.isRegularFile(atPath: url.path) else { return path }
            let data = try Data(contentsOf: url)
            let hash = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
            return "\(path)=\(data.count)/\(hash)"
        }
    }

    private func interrupt(_ binary: URL, _ root: URL, _ phase: String, _ capacity: Int, _ id: UUID) async throws {
        let process = Process(), pipe = Pipe()
        let stderr = root.appendingPathComponent("child-\(phase).stderr")
        try Data().write(to: stderr)
        let file = try FileHandle(forWritingTo: stderr)
        defer { file.closeFile() }
        process.executableURL = binary
        process.arguments = ["transaction", root.path, phase, String(capacity), id.uuidString]
        process.standardError = file
        process.standardOutput = pipe
        let reader = PipeLineReader(fileHandle: pipe.fileHandleForReading)
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let line = try await nextAirTTYTestEvent(reader.lines, "R4.\(phase)", timeout: airTTYRealProcessTestHangLimit,
                                                 where: { $0.hasPrefix("PARK ") })
        XCTAssertEqual(line, "PARK \(phase) \(process.processIdentifier)")
        XCTAssertEqual(kill(process.processIdentifier, SIGKILL), 0)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGKILL)
        let log = try archiveCheckpointStderr(stderr, destination: nil)
        print("R4.\(phase) \(line) SIGKILL=\(process.terminationStatus) stderr=\(log.debugDescription) before=\(try inventory(root))")
    }

    private func verify(_ root: URL, _ capacity: Int, _ expected: [TerminalCheckpoint]) async throws {
        let store = TerminalCheckpointStore(directory: root, capacity: capacity)
        let access = try store.fixtureAccess("r4", "local")
        let all = try await store.all(using: access)
        XCTAssertEqual(Set(all.compactMap { $0.checkpoint?.sessionID }), Set(expected.map(\.sessionID)))
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(names.filter { $0.hasSuffix(".checkpoint") }), Set(expected.map { "\($0.sessionID).checkpoint" }))
        var used = 0
        for value in expected {
            let read = try await store.load(sessionID: value.sessionID, using: access)
            XCTAssertEqual(read?.checkpoint, value)
            let raw = try Data(contentsOf: root.appendingPathComponent("\(value.sessionID).checkpoint"))
            XCTAssertEqual(raw, try bytes(value))
            used += raw.count
        }
        XCTAssertLessThanOrEqual(used, capacity)
        print("R4 load/all=\(expected.map(\.title)) used=\(used)/\(capacity) after=\(try inventory(root))")
    }

    func testR4InterruptedCommitAndRecovery() async throws {
        let fixture = try TerminalCheckpointNetdFixture(tag: "r4")
        defer { fixture.stop() }
        let netd = try await fixture.startNetd()
        let binary = try fixture.ensureCheckpointClientBinary()
        let client = fixture.makeClient()
        let pty = try await client.openPTY(.init(serverID: "r4", local: true, host: "", port: 0, username: ""),
            size: .init(cols: 80, rows: 24), term: "xterm-256color", name: "r4", labels: [:],
            interactive: false, requestContext: .init(source: .background))
        let ptyID = try XCTUnwrap(pty.ptySessionID)
        let host = RealControllerPTYDriver(handle: pty)
        try await host.sendCommand("stty -echo; PS1=''; printf 'R4%s=%s\\n' PID \"$$\"")
        try await host.waitForOutput(containing: "R4PID=")
        let pid = try XCTUnwrap(Int32(host.currentTail.components(separatedBy: "R4PID=").last!.prefix(while: \.isNumber)))
        for phase in 1...10 {
            let tx = UUID()
            let root = fixture.scratch.appendingPathComponent(tx.uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let incoming = try snapshot(tx, ptyID, "new", rows: 700)
            let data = try bytes(incoming)
            let capacity = data.count
            try data.write(to: root.appendingPathComponent("incoming"))
            var old = try [snapshot(UUID(), ptyID, "victim1"), snapshot(UUID(), ptyID, "victim2")]
            if [2, 4, 6, 9, 10].contains(phase) { old.append(try snapshot(tx, ptyID, "old")) }
            let required = try old.map { try bytes($0).count }.reduce(0, +)
            guard required < capacity else { throw POSIXError(.ENOSPC) }
            do {
                let seed = TerminalCheckpointStore(directory: root, capacity: capacity)
                for value in old { try await seed.save(value) }
            }
            print("R4.\(phase) tx=\(tx) pty=\(ptyID) pid=\(pid) old=\(try inventory(root))")
            try await interrupt(binary, root, String(phase), capacity, tx)
            if phase == 9 { try await interrupt(binary, root, "9b", capacity, tx) }
            if phase == 10 {
                let backup = root.appendingPathComponent(".airtty-transaction/\(tx).old")
                XCTAssertEqual(try Data(contentsOf: backup), try bytes(old.last!))
            }
            let expected = [6, 7].contains(phase) ? [incoming] : old
            for _ in 0..<2 { try await verify(root, capacity, expected) }
            XCTAssertTrue(netd.isRunning)
            XCTAssertEqual(kill(pid, 0), 0)
            let marker = "R4-\(phase)-\(pid)"
            try await host.sendCommand("printf 'R4-\(phase)-%s\\n' \"$$\"")
            try await host.waitForOutput(containing: marker)
            XCTAssertEqual(host.currentTail.components(separatedBy: marker).count, 2)
            print("R4 continuous=\(marker)")
        }
        await host.close()
    }
}
#endif
