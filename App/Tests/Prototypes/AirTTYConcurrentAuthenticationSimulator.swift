import Foundation
import SwiftUI

@main
private struct AirTTYConcurrentAuthenticationSimulator: App {
    @State private var report = "Authenticating Terminal, SFTP and Fleet…"

    var body: some Scene {
        WindowGroup {
            Text(report)
                .padding()
                .task { await verify() }
        }
    }

    private func verify() async {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["AIRTTY_C1_PORT"].flatMap(Int.init),
              let run = environment["AIRTTY_C1_RUN"].flatMap(UUID.init(uuidString:)) else {
            write("FAIL", "Missing loopback fixture port or run ID")
            return
        }
        do {
            let output = URL.documentsDirectory.appendingPathComponent("concurrent-auth/\(run.uuidString)")
            let state = URL.temporaryDirectory.appendingPathComponent("airtty-c1-\(run.uuidString)", isDirectory: true)
            let runtime = try AirTTYInProcessRuntime.start(stateDirectory: state)
            let result = try await AirTTYConcurrentAuthenticationScenario.run(
                runtime.connectionClient, port: port, evidence: output, platform: "iPhone Simulator with real cbridge"
            )
            write("PASS", result)
        } catch {
            write("FAIL", String(describing: error))
        }
    }

    private func write(_ status: String, _ detail: String) {
        report = detail
        FileHandle.standardOutput.write(Data("AIRTTY-C1 \(status) \(detail)\n".utf8))
    }
}
