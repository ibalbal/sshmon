#if DEBUG && os(macOS)
import Darwin
import Foundation
@testable import SSHMonCore

func runCrashTransaction(_ args: [String]) async throws {
    let root = URL(fileURLWithPath: args[2])
    let phase = args[3]
    guard let capacity = Int(args[4]), let id = UUID(uuidString: args[5]),
          let value = try TerminalCheckpoint.decode(Data(contentsOf: root.appendingPathComponent("incoming")), sessionID: id)
    else { throw POSIXError(.EINVAL) }
    @Sendable func park() -> Never {
        FileHandle.standardOutput.write(Data("PARK \(phase) \(getpid())\n".utf8))
        while true { pause() }
    }
    let stop: [String: CheckpointStep] = [
        "1": .intent, "2": .replace, "3": .victim(0), "4": .victim(1), "5": .marker,
        "6": .afterMarker, "7": .partialCleanup, "8": .rollback(1),
        "9": .marker, "9b": .rollback(2)
    ]
    let store = TerminalCheckpointStore(directory: root, capacity: capacity, step: { step in
        if step == stop[phase] { park() }
        if (phase == "8" || phase == "10") && step == .marker { throw POSIXError(.EIO) }
        if phase == "10" && step == .rollback(0) { throw POSIXError(.EIO) }
    })
    let authority = store.authority
    guard let login = authority.signIn(account: value.accountID),
          let access = authority.access(.init(login: login,
            hostNodeID: value.hostNodeID, policy: .persist)),
          let owner = authority.bind(access, session: id, hosting: .localDaemon, pty: value.ptySessionID,
            target: .unspecified, scope: .owner), let permit = authority.issueSave(owner)
    else { throw POSIXError(.EPERM) }
    do { try await store.save(value, using: permit) }
    catch let error as POSIXError where error.code == .EIO && phase == "10" { park() }
    throw POSIXError(.EINVAL)
}
#endif
