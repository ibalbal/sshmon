#if !SSHMON_MAS
import Darwin
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// launchd as the tests see it: records registration and kickstarts, and
/// serves whatever paths the controller uses.
final class AirTTYMockLaunchAgentService: DaemonLaunchAgentServicing, @unchecked Sendable {
    let plistName: String = DaemonLaunchAgentController.defaultPlistName
    private let lock = NSLock()
    private let bundled: Bool
    private var status: DaemonLaunchAgentStatus
    private let statusAfterRegister: DaemonLaunchAgentStatus
    private let registerError: (any Error)?
    private let kickstartError: (any Error)?
    private var registrations = 0
    private var kickstartRequests: [Bool] = []
    private var loginItemOpens = 0
    private var unregistrations = 0

    init(
        bundled: Bool,
        status: DaemonLaunchAgentStatus,
        statusAfterRegister: DaemonLaunchAgentStatus? = nil,
        registerError: (any Error)? = nil,
        kickstartError: (any Error)? = nil
    ) {
        self.bundled = bundled
        self.status = status
        self.statusAfterRegister = statusAfterRegister ?? status
        self.registerError = registerError
        self.kickstartError = kickstartError
    }

    var registerCalls: Int { lock.withLock { registrations } }
    /// One entry per `kickstart`: true when it carried `-k`.
    var kickstarts: [Bool] { lock.withLock { kickstartRequests } }
    var loginItemSettingsOpens: Int { lock.withLock { loginItemOpens } }
    var unregisterCalls: Int { lock.withLock { unregistrations } }

    var isPlistBundled: Bool { bundled }
    func serves(controlSocketPath: String, stateDirectory: URL) -> Bool { bundled }
    func currentStatus() -> DaemonLaunchAgentStatus { lock.withLock { status } }

    func register() throws {
        try lock.withLock {
            registrations += 1
            if let registerError { throw registerError }
            status = statusAfterRegister
        }
    }

    func kickstart(restarting: Bool) async throws {
        try lock.withLock {
            kickstartRequests.append(restarting)
            if let kickstartError { throw kickstartError }
        }
    }

    func openLoginItemsSettings() {
        lock.withLock { loginItemOpens += 1 }
    }

    func unregister() async throws {
        lock.withLock {
            unregistrations += 1
            status = .notRegistered
        }
    }
}

/// The controller's recovery waits, recorded instead of waited. With
/// `holding`, a wait stays suspended until its task is cancelled.
final class AirTTYRecoveryPauses: Sendable {
    private let recorded = OSAllocatedUnfairLock<[Duration]>(initialState: [])
    private let held = OSAllocatedUnfairLock<[AsyncStream<Void>.Continuation]>(initialState: [])
    private let holding: Bool

    init(holding: Bool = false) {
        self.holding = holding
    }

    deinit {
        held.withLock { $0.forEach { $0.finish() } }
    }

    var pauses: [Duration] { recorded.withLock { $0 } }

    @Sendable func wait(_ pause: Duration) async throws {
        recorded.withLock { $0.append(pause) }
        guard holding else { return }
        let (release, continuation) = AsyncStream<Void>.makeStream()
        held.withLock { $0.append(continuation) }
        for await _ in release {}
        throw CancellationError()
    }
}

/// A fake sshmon-netd: it records its arguments, takes `<state-dir>/netd.lock`
/// like netd (a held lock exits 75), listens on the control socket, and exits
/// 0 at stdin EOF (`--exit-with-parent`) or with the code a test writes to
/// its control FIFO. Status requests succeed while the socket accepts.
struct AirTTYFakeNetd {
    let root: URL
    let executable: URL
    let socketDirectory: URL
    let socket: URL
    let stateDirectory: URL
    private let arguments: URL
    private let control: URL
    private let reported = OSAllocatedUnfairLock(initialState: MeshDaemonStatus(running: true))

    init(exitOnLaunch: [Int: Int32] = [:], preamble: String = "") throws {
        root = URL(fileURLWithPath: "/tmp/at-netd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        executable = root.appendingPathComponent("sshmon-netd")
        socketDirectory = root.appendingPathComponent("run", isDirectory: true)
        socket = socketDirectory.appendingPathComponent("c.sock")
        stateDirectory = root.appendingPathComponent("state", isDirectory: true)
        arguments = root.appendingPathComponent("launches")
        control = root.appendingPathComponent("control")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard Darwin.mkfifo(control.path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let exits = exitOnLaunch.map { launch, code in
            "[ $(( $(/usr/bin/wc -l < \"\(arguments.path)\") )) -eq \(launch) ] && exit \(code)"
        }.joined(separator: "\n")
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(arguments.path)"
        \(exits)
        \(preamble)
        \(Self.serve(lock: "$3/netd.lock", socket: "$5", control: control.path))

        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    /// Shell that serves `socket` until stdin EOF or a code on `control`.
    static func serve(lock: String, socket: String, control: String) -> String {
        """
        exec /usr/bin/perl -e '
          use Fcntl qw(:flock); use IO::Socket::UNIX; use IO::Select; use Socket;
          my ($lockpath, $sock, $ctl) = @ARGV;
          open(my $lock, ">>", $lockpath) or exit 70;
          flock($lock, LOCK_EX | LOCK_NB) or exit 75;
          unlink $sock; umask 0177;
          my $listener = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $sock, Listen => 8) or exit 71;
          open(my $control, "+<", $ctl) or exit 72;
          my $select = IO::Select->new(\\*STDIN, $control, $listener);
          while (1) {
            for my $ready ($select->can_read) {
              if ($ready == $listener) { my $c = $listener->accept; close $c if $c; next }
              if ($ready == $control) { my $code = <$control>; unlink $sock; exit int($code) }
              my $n = sysread(STDIN, my $buf, 512);
              if (!$n) { unlink $sock; exit 0 }
            }
          }
        ' "\(lock)" "\(socket)" "\(control)"
        """
    }

    /// The status the fake reports while it accepts connections.
    func report(_ status: MeshDaemonStatus) {
        reported.withLock { $0 = status }
    }

    /// Makes the running fake exit with `code`.
    func exit(with code: Int32) throws {
        let fd = Darwin.open(control.path, O_WRONLY | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        let line = Array("\(code)\n".utf8)
        guard Darwin.write(fd, line, line.count) == line.count else { throw POSIXError(.EIO) }
    }

    var client: MacDaemonLifecycleTests.SequencedUpgradeIPCClient {
        let socket = socket.path
        let reported = reported
        return MacDaemonLifecycleTests.SequencedUpgradeIPCClient(statuses: []) {
            guard airTTYUnixSocketAccepts(socket) else { throw MeshIPCError.daemonUnavailable }
            return reported.withLock { $0 }
        }
    }

    @MainActor
    func controller(
        client: (any MeshIPCClientProtocol)? = nil,
        launchAgent: AirTTYMockLaunchAgentService? = nil,
        startupTimeout: Duration = .seconds(10),
        recovery: AirTTYRecoveryPauses = AirTTYRecoveryPauses(holding: true)
    ) -> MeshDaemonController {
        MeshDaemonController(
            isDemo: false,
            customSocketPath: socket.path,
            customStateDirectory: stateDirectory,
            ipcClient: client ?? self.client,
            netdURLProvider: { executable },
            launchAgentController: DaemonLaunchAgentController(
                service: launchAgent ?? AirTTYMockLaunchAgentService(bundled: false, status: .notFound)
            ),
            startupTimeout: startupTimeout,
            recoveryDelay: recovery.wait
        )
    }

    func launchArguments() throws -> [Substring] {
        guard FileManager.default.fileExists(atPath: arguments.path) else { return [] }
        return try String(contentsOf: arguments, encoding: .utf8).split(separator: "\n")
    }

    /// Whether nothing holds the state directory lock.
    func lockIsFree() throws -> Bool {
        let fd = Darwin.open(stateDirectory.appendingPathComponent("netd.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        // The function, not the struct of the same name.
        let lockFile: (Int32, Int32) -> Int32 = Darwin.flock(_:_:)
        return lockFile(fd, LOCK_EX | LOCK_NB) == 0
    }

    func remove() throws {
        try FileManager.default.removeItem(at: root)
    }
}

/// Whether a Unix socket at `path` accepts a connection.
func airTTYUnixSocketAccepts(_ path: String) -> Bool {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.copyBytes(from: bytes)
    }
    return withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    } == 0
}
#endif
