#if !SSHMON_MAS
import Darwin
import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac
import SSHMonShared

/// launchd as the tests see it: records every call, registration and kickstarts.
final class AirTTYMockLaunchAgentService: DaemonLaunchAgentServicing, @unchecked Sendable {
    enum RecordedEvent: Equatable, Sendable {
        case register
        case kickstart(restarting: Bool)
    }

    let plistName: String = DaemonLaunchAgentController.defaultPlistName
    private let lock = NSLock()
    private let bundled: Bool
    private var status: DaemonLaunchAgentStatus
    private let statusAfterRegister: DaemonLaunchAgentStatus
    private var jobState: DaemonLaunchAgentJobState
    private var nextMockPID: Int32
    private let autoAdvanceJobOnKickstart: Bool
    private var registerError: (any Error)?
    private let registerHandler: (@Sendable (Int) throws -> DaemonLaunchAgentStatus)?
    private let jobStateHandler: (@Sendable (Int) async -> DaemonLaunchAgentJobState)?
    private let kickstartError: (any Error)?
    private let kickstartHandler: (@Sendable (Bool, Int) throws -> Void)?
    private var recordedEvents: [RecordedEvent] = []
    /// Subscribers of `kickstartEvents`. The same lock as the event log, so a
    /// subscriber either sees a kickstart in the log or receives it afterwards.
    private var kickstartWaiters: [UUID: AsyncStream<Bool>.Continuation] = [:]
    private var loginItemOpens = 0
    private var jobStateQueryCount = 0
    private var calls = 0

    init(
        bundled: Bool,
        status: DaemonLaunchAgentStatus,
        statusAfterRegister: DaemonLaunchAgentStatus? = nil,
        initialJobState: DaemonLaunchAgentJobState? = nil,
        autoAdvanceJobOnKickstart: Bool = true,
        registerError: (any Error)? = nil,
        registerHandler: (@Sendable (Int) throws -> DaemonLaunchAgentStatus)? = nil,
        jobStateHandler: (@Sendable (Int) async -> DaemonLaunchAgentJobState)? = nil,
        kickstartError: (any Error)? = nil,
        kickstartHandler: (@Sendable (Bool, Int) throws -> Void)? = nil
    ) {
        self.bundled = bundled
        self.status = status
        self.statusAfterRegister = statusAfterRegister ?? status
        let defaultPID = Int32(AirTTYFakeNetd.launchdStatusPID)
        let resolvedJob = initialJobState ?? (status == .enabled
            ? .running(DaemonLaunchAgentJobIdentity(pid: defaultPID, startSeconds: 1, startMicroseconds: 0))
            : .stopped)
        self.jobState = resolvedJob
        if case .running(let identity) = resolvedJob {
            self.nextMockPID = max(defaultPID, identity.pid)
        } else {
            self.nextMockPID = defaultPID
        }
        self.autoAdvanceJobOnKickstart = autoAdvanceJobOnKickstart
        self.registerError = registerError
        self.registerHandler = registerHandler
        self.jobStateHandler = jobStateHandler
        self.kickstartError = kickstartError
        self.kickstartHandler = kickstartHandler
    }

    deinit {
        let waiters = lock.withLock { () -> [AsyncStream<Bool>.Continuation] in
            let current = Array(kickstartWaiters.values)
            kickstartWaiters.removeAll()
            return current
        }
        for waiter in waiters { waiter.finish() }
    }

    private static func projectKickstarts(from events: [RecordedEvent]) -> [Bool] {
        events.compactMap { event in
            if case .kickstart(let restarting) = event { return restarting }
            return nil
        }
    }

    var registerCalls: Int { lock.withLock { recordedEvents.reduce(0) { $0 + ($1 == .register ? 1 : 0) } } }
    /// One entry per `kickstart`: true when it carried `-k`.
    var kickstarts: [Bool] { lock.withLock { Self.projectKickstarts(from: recordedEvents) } }
    /// Ordered lifecycle operations (`register`, `kickstart`).
    var events: [RecordedEvent] { lock.withLock { recordedEvents } }
    var jobStateCalls: Int { lock.withLock { jobStateQueryCount } }

    var currentRunningPID: Int32? {
        lock.withLock {
            if case .running(let identity) = jobState { return identity.pid }
            return nil
        }
    }

    /// Every kickstart, including ones that happened before the caller subscribed.
    /// `true` means the call carried `-k`. Observation cannot see `kickstarts`.
    func kickstartEvents() -> AsyncStream<Bool> {
        let (events, waiter) = AsyncStream<Bool>.makeStream()
        let id = UUID()
        let pending = lock.withLock { () -> [Bool] in
            kickstartWaiters[id] = waiter
            return Self.projectKickstarts(from: recordedEvents)
        }
        waiter.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.kickstartWaiters.removeValue(forKey: id) }
        }
        for restarting in pending { waiter.yield(restarting) }
        return events
    }
    var loginItemSettingsOpens: Int { lock.withLock { loginItemOpens } }
    /// Calls that would reach SMAppService or launchctl: status, job state,
    /// register, kickstart and Login Items.
    var serviceCalls: Int { lock.withLock { calls } }

    /// The user approved (or revoked) the agent in Login Items.
    func setStatus(_ next: DaemonLaunchAgentStatus) {
        lock.withLock { status = next }
    }

    func setJobState(_ next: DaemonLaunchAgentJobState) {
        lock.withLock {
            jobState = next
            if case .running(let identity) = next {
                nextMockPID = max(nextMockPID, identity.pid)
            }
        }
    }

    /// Simulates launchd replacing the running job with a distinct PID/start-time instance.
    @discardableResult
    func replaceRunningJob() -> DaemonLaunchAgentJobIdentity {
        lock.withLock {
            nextMockPID += 1
            let identity = DaemonLaunchAgentJobIdentity(pid: nextMockPID, startSeconds: UInt64(nextMockPID), startMicroseconds: 0)
            jobState = .running(identity)
            return identity
        }
    }

    /// What the next `register` meets: an error, or nil to succeed.
    func setRegisterError(_ error: (any Error)?) {
        lock.withLock { registerError = error }
    }

    var isPlistBundled: Bool { bundled }
    func currentStatus() -> DaemonLaunchAgentStatus {
        lock.withLock {
            calls += 1
            return status
        }
    }

    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        lock.withLock { pid == expected.pid && jobState == .running(expected) }
    }
    func currentJobState() async -> DaemonLaunchAgentJobState {
        let (attempt, handler, current) = lock.withLock {
            () -> (Int, (@Sendable (Int) async -> DaemonLaunchAgentJobState)?, DaemonLaunchAgentJobState) in
            calls += 1
            jobStateQueryCount += 1
            return (jobStateQueryCount, jobStateHandler, jobState)
        }
        if let handler {
            let next = await handler(attempt)
            lock.withLock {
                jobState = next
                if case .running(let identity) = next { nextMockPID = max(nextMockPID, identity.pid) }
            }
            return next
        }
        return current
    }

    func register() throws {
        let (attempt, handler, error, fallbackStatus) = lock.withLock {
            () -> (Int, (@Sendable (Int) throws -> DaemonLaunchAgentStatus)?, (any Error)?, DaemonLaunchAgentStatus) in
            calls += 1
            recordedEvents.append(.register)
            let count = recordedEvents.reduce(0) { $0 + ($1 == .register ? 1 : 0) }
            return (count, registerHandler, registerError, statusAfterRegister)
        }
        if let handler {
            let nextStatus = try handler(attempt)
            lock.withLock { status = nextStatus }
            return
        }
        if let error { throw error }
        lock.withLock { status = fallbackStatus }
    }

    func kickstart(restarting: Bool) async throws {
        let (waiters, attempt, handler, error) = lock.withLock {
            () -> ([AsyncStream<Bool>.Continuation], Int, (@Sendable (Bool, Int) throws -> Void)?, (any Error)?) in
            calls += 1
            recordedEvents.append(.kickstart(restarting: restarting))
            let count = Self.projectKickstarts(from: recordedEvents).count
            return (Array(kickstartWaiters.values), count, kickstartHandler, kickstartError)
        }
        for waiter in waiters { waiter.yield(restarting) }
        if let handler {
            try handler(restarting, attempt)
        } else if let error {
            throw error
        }
        lock.withLock {
            guard autoAdvanceJobOnKickstart else { return }
            if restarting {
                nextMockPID += 1
                jobState = .running(DaemonLaunchAgentJobIdentity(pid: nextMockPID, startSeconds: UInt64(nextMockPID), startMicroseconds: 0))
            } else if jobState == .stopped || jobState == .missing {
                jobState = .running(DaemonLaunchAgentJobIdentity(pid: nextMockPID, startSeconds: UInt64(nextMockPID), startMicroseconds: 0))
            }
        }
    }

    func openLoginItemsSettings() {
        lock.withLock {
            calls += 1
            loginItemOpens += 1
        }
    }
}

/// The controller's recovery waits, recorded instead of waited. With
/// `holding`, a wait stays suspended until its task is cancelled.
final class AirTTYRecoveryPauses: Sendable {
    private struct State {
        var pauses: [Duration] = []
        var cancellations = 0
        var held: [UUID: AsyncStream<Void>.Continuation] = [:]
        var pauseWaiters: [UUID: AsyncStream<Duration>.Continuation] = [:]
        var cancellationWaiters: [UUID: AsyncStream<Int>.Continuation] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let holding: Bool

    init(holding: Bool = false) {
        self.holding = holding
    }

    deinit {
        let (held, pauseWaiters, cancelWaiters) = state.withLock { s in
            let result = (Array(s.held.values), Array(s.pauseWaiters.values), Array(s.cancellationWaiters.values))
            s.held.removeAll()
            s.pauseWaiters.removeAll()
            s.cancellationWaiters.removeAll()
            return result
        }
        held.forEach { $0.finish() }
        pauseWaiters.forEach { $0.finish() }
        cancelWaiters.forEach { $0.finish() }
    }

    var pauses: [Duration] { state.withLock { $0.pauses } }
    var cancellationCount: Int { state.withLock { $0.cancellations } }

    func pauseEvents() -> AsyncStream<Duration> {
        let (stream, waiter) = AsyncStream<Duration>.makeStream()
        let id = UUID()
        let existing = state.withLock { s -> [Duration] in
            s.pauseWaiters[id] = waiter
            return s.pauses
        }
        waiter.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.pauseWaiters.removeValue(forKey: id) }
        }
        for pause in existing { waiter.yield(pause) }
        return stream
    }

    func cancellationEvents() -> AsyncStream<Int> {
        let (stream, waiter) = AsyncStream<Int>.makeStream()
        let id = UUID()
        let count = state.withLock { s -> Int in
            s.cancellationWaiters[id] = waiter
            return s.cancellations
        }
        waiter.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.cancellationWaiters.removeValue(forKey: id) }
        }
        if count > 0 { waiter.yield(count) }
        return stream
    }

    func releaseHeld() {
        let held = state.withLock { s -> [AsyncStream<Void>.Continuation] in
            let current = Array(s.held.values)
            s.held.removeAll()
            return current
        }
        for continuation in held { continuation.finish() }
    }

    @Sendable func wait(_ pause: Duration) async throws {
        let waiters = state.withLock { s -> [AsyncStream<Duration>.Continuation] in
            s.pauses.append(pause)
            return Array(s.pauseWaiters.values)
        }
        for waiter in waiters { waiter.yield(pause) }
        guard holding else { return }
        try Task.checkCancellation()
        let id = UUID()
        let (release, continuation) = AsyncStream<Void>.makeStream()
        state.withLock { $0.held[id] = continuation }
        await withTaskCancellationHandler {
            for await _ in release {}
        } onCancel: {
            let (cont, count, cancelWaiters) = state.withLock { s -> (AsyncStream<Void>.Continuation?, Int, [AsyncStream<Int>.Continuation]) in
                let pending = s.held.removeValue(forKey: id)
                s.cancellations += 1
                return (pending, s.cancellations, Array(s.cancellationWaiters.values))
            }
            cont?.finish()
            for waiter in cancelWaiters { waiter.yield(count) }
        }
        if Task.isCancelled { throw CancellationError() }
    }
}

/// A fake sshmon-netd: it records its arguments, takes `<state-dir>/netd.lock`
/// like netd (a held lock exits 75), listens on the control socket, and exits
/// 0 at stdin EOF (`--exit-with-parent`) or with the code a test writes to
/// its control FIFO. Status requests succeed while the socket accepts.
///
/// `root` is a scratch home: `dataRoot` is the default data root for it, not
/// moved by `AIRTTY_DATA_ROOT`, so with a mock launchd its controller may run
/// netd in managed mode while every path stays in scratch. With
/// `overridingDataRoot`, `AIRTTY_DATA_ROOT` points into scratch instead.
struct AirTTYFakeNetd {
    let root: URL
    let dataRoot: AirTTYDataPaths.Root
    let executable: URL
    let socketDirectory: URL
    let socket: URL
    let stateDirectory: URL
    private let arguments: URL
    private let control: URL
    private let reported = OSAllocatedUnfairLock(initialState: MeshDaemonStatus(running: true))
    /// Pid the status channel returns only after launchd has been kickstarted.
    static let launchdStatusPID = 8801

    init(exitOnLaunch: [Int: Int32] = [:], preamble: String = "", overridingDataRoot: Bool = false) throws {
        root = URL(fileURLWithPath: "/tmp/at-netd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let environment = overridingDataRoot ? [AirTTYDataPaths.rootOverrideKey: root.appendingPathComponent("data").path] : [:]
        dataRoot = try AirTTYDataPaths.resolve(
            environment: environment, isXCTestHost: false, homeDirectory: root.path, uid: AirTTYDataPaths.currentUID()
        )
        executable = root.appendingPathComponent("sshmon-netd")
        socket = URL(fileURLWithPath: dataRoot.controlSocketPath)
        socketDirectory = socket.deletingLastPathComponent()
        stateDirectory = dataRoot.stateDirectory
        arguments = root.appendingPathComponent("launches")
        control = root.appendingPathComponent("control")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard Darwin.mkfifo(control.path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let exits = exitOnLaunch.map { launch, code in
            "[ $(( $(/usr/bin/wc -l < \"\(arguments.path)\") )) -eq \(launch) ] && exit \(code)"
        }.joined(separator: "\n")
        try """
        #!/bin/sh
        if [ -e "\(publicationGate.path)" ]; then
          trap 'code=$?; printf "%s\\n" "$code" > "\(publicationExit.path)"' EXIT
        fi
        printf '%s\\n' "$*" >> "\(arguments.path)"
        \(exits)
        \(preamble)
        \(Self.serve(lock: "$3/netd.lock", socket: "$5", control: control.path, gate: publicationGate.path, parked: publicationParked.path, early: publicationExit.path, pidFile: livePIDFile.path))

        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    private var publicationGate: URL { root.appendingPathComponent("publish-gate") }
    private var publicationParked: URL { root.appendingPathComponent("publish-parked") }
    private var publicationExit: URL { root.appendingPathComponent("publish-exit") }
    private var livePIDFile: URL { root.appendingPathComponent("current-pid") }

    func liveChildPID() -> Int32? {
        guard let text = try? String(contentsOf: livePIDFile, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The next launch listens on a private name and waits. `release` lets it rename
    /// onto the public socket, and that launch deletes the gate so a later start does not stop.
    func holdNextSocketPublication() throws -> AirTTYSocketPublicationHold {
        unlink(publicationExit.path)
        if mkfifo(publicationGate.path, 0o600) != 0 || mkfifo(publicationParked.path, 0o600) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let gate = Darwin.open(publicationGate.path, O_RDWR | O_CLOEXEC)
        let parked = Darwin.open(publicationParked.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard gate >= 0, parked >= 0 else {
            if gate >= 0 { Darwin.close(gate) }
            if parked >= 0 { Darwin.close(parked) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return AirTTYSocketPublicationHold(gate: gate, parked: parked, exitPath: publicationExit.path)
    }

    /// Shell that serves `socket` until stdin EOF or a code on `control`.
    /// The public path appears only after listen, by renaming a private socket onto it
    /// (the same order as netd's `publishControlSocket`). A gate file stops that rename once:
    /// the process writes `parked`, reads one release, then deletes the gate.
    /// `exec` keeps this process as the lock holder. Exiting before `parked` writes `early`.
    static func serve(lock: String, socket: String, control: String, gate: String, parked: String, early: String, pidFile: String) -> String {
        """
        exec /usr/bin/perl -e '
          use Fcntl qw(:flock); use IO::Socket::UNIX; use IO::Select;
          my ($lockpath, $sock, $ctl, $gate, $parked, $early, $pidfile) = @ARGV;
          my $parked_ok = 0;
          my $watch = defined $gate && -e $gate;
          END {
            return if $parked_ok || !$watch;
            open(my $e, ">", $early) or return;
            print $e "$?\\n";
            close $e;
          }
          open(my $lock, ">>", $lockpath) or exit 70;
          flock($lock, LOCK_EX | LOCK_NB) or exit 75;
          unlink $sock; umask 0177;
          my $dir = $sock; $dir =~ s{/[^/]+$}{};
          my $tmp = $dir . "/.c$$";
          unlink $tmp;
          my $listener = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $tmp, Listen => 8) or exit 71;
          if ($watch) {
            open(my $p, ">", $parked) or exit 74;
            print $p "parked\\n";
            close $p;
            $parked_ok = 1;
            open(my $g, "<", $gate) or exit 74;
            my $hold = IO::Select->new($g, \\*STDIN);
            my $released = 0;
            while (!$released) {
              for my $ready ($hold->can_read) {
                if (fileno($ready) == fileno($g)) {
                  sysread($g, my $byte, 64);
                  unlink $gate;
                  $released = 1;
                  next
                }
                my $n = sysread(STDIN, my $buf, 512);
                if (!$n) { unlink $tmp; exit 0 }
              }
            }
          }
          my $ptmp = $pidfile . ".tmp$$";
          if (open(my $pf, ">", $ptmp)) { print $pf "$$\\n"; close $pf; rename($ptmp, $pidfile); }
          rename($tmp, $sock) or exit 73;
          open(my $control, "+<", $ctl) or exit 72;
          my $select = IO::Select->new(\\*STDIN, $control, $listener);
          while (1) {
            for my $ready ($select->can_read) {
              if ($ready == $listener) { my $c = $listener->accept; close $c if $c; next }
              if ($ready == $control) { my $code = <$control>; unlink $sock; unlink $pidfile; exit int($code) }
              my $n = sysread(STDIN, my $buf, 512);
              if (!$n) { unlink $sock; unlink $pidfile; exit 0 }
            }
          }
        ' "\(lock)" "\(socket)" "\(control)" "\(gate)" "\(parked)" "\(early)" "\(pidFile)"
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

    /// A client of the fake: status is the reported one while the socket
    /// accepts; `restart` behaves like netd's `POST /v1/restart`, exiting 76
    /// only when the confirmed sessions are the live ones.
    var client: MacDaemonLifecycleTests.SequencedUpgradeIPCClient {
        client(launchdStartsNetdFor: nil)
    }

    /// The same client, where launchd's netd answers once `agent` is running
    /// and the fake child no longer holds the control socket (matching netd's
    /// `--lock-wait=forever` handoff).
    func client(
        launchdStartsNetdFor agent: AirTTYMockLaunchAgentService?,
        launchdAlreadyRunning: Bool = false
    ) -> MacDaemonLifecycleTests.SequencedUpgradeIPCClient {
        let socket = socket.path
        let reported = reported
        let fake = self
        let client = MacDaemonLifecycleTests.SequencedUpgradeIPCClient(
            readinessOverride: {
                if airTTYUnixSocketAccepts(socket) {
                    var answered = reported.withLock { $0 }
                    if answered.pid == 0, let pid = fake.liveChildPID() {
                        answered.pid = Int(pid)
                    }
                    let id = answered.pid > 0 ? "child-\(answered.pid)" : "child-live"
                    return MeshDaemonReadiness(status: answered, instanceID: id)
                }
                if let agent,
                   launchdAlreadyRunning || !agent.kickstarts.isEmpty,
                   let launchdPID = agent.currentRunningPID {
                    var answered = reported.withLock { $0 }
                    answered.pid = Int(launchdPID)
                    return MeshDaemonReadiness(status: answered, instanceID: "launchd-\(launchdPID)")
                }
                throw MeshIPCError.daemonUnavailable
            }
        )
        client.setPeerPIDProvider {
            guard airTTYUnixSocketAccepts(socket) else { return nil }
            return fake.liveChildPID()
        }
        client.answerRestart { confirmed in
            guard airTTYUnixSocketAccepts(socket) else { throw MeshIPCError.daemonUnavailable }
            guard Set(confirmed) == Set(fake.liveSessions), confirmed.count == fake.liveSessions.count else {
                throw MeshIPCError.sessionsChanged
            }
            try fake.exit(with: AirTTYDaemonExit.binaryReplaced.code)
        }
        return client
    }

    /// The live sessions the fake reports: those of its pending restart, or
    /// `s1`…`sN` for its active count.
    var liveSessions: [String] {
        reported.withLock { status in
            status.pendingRestart?.sessions ?? (0..<status.activePTYCount).map { "s\($0 + 1)" }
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
            dataRoot: dataRoot,
            ipcClient: client ?? self.client,
            defaults: .init(),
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
