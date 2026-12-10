import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHMonitorArgumentsTests: XCTestCase {
    private let config = SSHConnectionConfiguration(host: "example.invalid", username: "operator",
        authentication: .password, usesSSHConfig: false)
    private let socket = "/tmp/sshmon-test-only-mux"

    func testRealOpenSSHMasterDoesNotAskToShareEveryCollectorChannel() throws {
        let result = try effectiveConfiguration(SSHArguments.monitorMaster(config, controlPath: socket))
        XCTAssertTrue(["true", "yes"].contains(result["controlmaster"] ?? ""),
                      "ControlMaster=yes plus -M becomes ask in OpenSSH and breaks mux collectors")
        XCTAssertEqual(result["controlpath"], socket)
        XCTAssertEqual(result["stricthostkeychecking"], "ask")
        XCTAssertEqual(result["batchmode"], "no")
        XCTAssertEqual(result["pubkeyauthentication"], "false")
        XCTAssertTrue(["none", "none none"].contains(result["ipqos"] ?? ""), "Must disable OpenSSH 10.x DSCP EF QoS to avoid ISP/Wi-Fi/TUN packet policing stalls, got: \(result["ipqos"] ?? "nil")")
    }

    func testRealOpenSSHCollectorsShareMasterAndNeverRequestAnotherPassword() throws {
        let result = try effectiveConfiguration(SSHArguments.monitorSession(config, controlPath: socket))
        XCTAssertEqual(result["controlmaster"], "false")
        XCTAssertEqual(result["controlpath"], socket)
        XCTAssertEqual(result["batchmode"], "yes")
        XCTAssertTrue(["true", "yes"].contains(result["stricthostkeychecking"] ?? ""))
        XCTAssertEqual(result["proxycommand"], "/usr/bin/false")
        XCTAssertTrue(["none", "none none"].contains(result["ipqos"] ?? ""), "got: \(result["ipqos"] ?? "nil")")
    }

    func testRealOpenSSHTimeoutIsIndependentForEachHost() throws {
        var second = config; second.identifier = "second"; second.host = "second.invalid"; second.connectionTimeoutSeconds = 120
        let firstOptions = try effectiveConfiguration(SSHArguments.monitorMaster(config, controlPath: socket))
        let secondOptions = try effectiveConfiguration(SSHArguments.monitorMaster(second, controlPath: socket + "-second"))
        XCTAssertEqual(firstOptions["connecttimeout"], "30")
        XCTAssertEqual(secondOptions["connecttimeout"], "120")
    }

    func testMissingMasterFallsBackToFalseProxyWithoutOpeningNewNetworkConnection() throws {
        let task = Process(), error = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        task.arguments = ["-vv"] + SSHArguments.monitorSession(config, controlPath: socket + UUID().uuidString.prefix(8))
        task.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
        task.standardInput = FileHandle.nullDevice; task.standardOutput = FileHandle.nullDevice
        task.standardError = error
        try task.run()
        let diagnostic = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 255)
        XCTAssertTrue(diagnostic.contains("Executing proxy command: exec /usr/bin/false"), diagnostic)
        XCTAssertFalse(diagnostic.contains("Connecting to example.invalid"), diagnostic)
    }

    func testUserSSHConfigProxyIsDetected() {
        XCTAssertFalse(SSHUserConfigProxyProbe.outputDefinesProxy("user root\nhostname 1.2.3.4\nproxyusefdpass no\n"))
        XCTAssertFalse(SSHUserConfigProxyProbe.outputDefinesProxy("proxycommand none\nproxyjump none\n"))
        XCTAssertTrue(SSHUserConfigProxyProbe.outputDefinesProxy("hostname x\nproxyjump bastion@10.0.0.1\n"))
        XCTAssertTrue(SSHUserConfigProxyProbe.outputDefinesProxy("proxycommand nc -X 5 -x 127.0.0.1:7890 %h %p\n"))
    }

    // -G evaluates the actual system SSH options and exits without any network,
    // credential, host-key or server changes. This tests OpenSSH's real semantics.
    private func effectiveConfiguration(_ arguments: [String]) throws -> [String: String] {
        let task = Process(), output = Pipe(), error = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        task.arguments = ["-G"] + arguments
        task.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output; task.standardError = error
        try task.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        var result: [String: String] = [:]
        for line in String(decoding: bytes, as: UTF8.self).split(separator: "\n") {
            let entry = line.split(separator: " ", maxSplits: 1)
            if entry.count == 2 { result[String(entry[0])] = String(entry[1]) }
        }
        return result
    }
}
