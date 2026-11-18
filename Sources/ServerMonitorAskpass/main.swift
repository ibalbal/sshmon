import Foundation
import Darwin
import ServerMonitorCore

// This process never opens a UI or reads Keychain itself. Its stdout is the
// private pipe created by OpenSSH, not an application diagnostic stream.
let environment = ProcessInfo.processInfo.environment
guard CommandLine.arguments.count == 2,
      let socket = environment["SERVERMONITOR_ASKPASS_SOCKET"],
      let token = environment["SERVERMONITOR_ASKPASS_TOKEN"],
      let pidText = environment["SERVERMONITOR_ASKPASS_SERVER_PID"],
      let pid = Int32(pidText), pid > 0 else { exit(1) }

do {
    guard let value = try SSHAskpassClient.reply(socketPath: socket, token: token,
                                               expectedServerPID: pid,
                                               prompt: CommandLine.arguments[1],
                                               hint: environment["SSH_ASKPASS_PROMPT"]),
          value.utf8.count <= 1_023, !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
        exit(1)
    }
    try FileHandle.standardOutput.write(contentsOf: Data((value + "\n").utf8))
    exit(0)
} catch { exit(1) }
