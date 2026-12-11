import Darwin
import Dispatch
import Foundation
import SSHMonSSHMac

#if !SSHMON_MAS
struct AirTTYControlSocketIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    static func waitForAppearance(path: String, replacing previous: Self?) async throws {
        let directory = (path as NSString).deletingLastPathComponent
        let fd = Darwin.open(directory, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .global())
        let check: @Sendable () -> Void = {
            if let current = Self(path: path), current != previous {
                continuation.yield(())
            }
        }
        source.setEventHandler(handler: check)
        // Register before checking, so publication during setup is observed.
        source.setRegistrationHandler(handler: check)
        source.setCancelHandler { _ = Darwin.close(fd) }
        source.activate()
        defer { source.cancel() }
        var iterator = events.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
        try Task.checkCancellation()
    }
}

enum AirTTYDaemonStartupError: LocalizedError {
    case exited(AirTTYDaemonExit, statusError: (any Error)? = nil)
    case launchAgentUnavailable
    case deadline

    var errorDescription: String? {
        switch self {
        case .exited(let exit, let statusError):
            let exitDescription = switch exit {
            case .status(let code): "进程退出码 \(code)"
            case .unavailable: "守护进程已退出，无法获取退出码"
            }
            let detail = statusError.map { " · \(cleanLabel($0.localizedDescription))" } ?? ""
            return exitDescription + detail
        case .launchAgentUnavailable:
            return "无法启动 LaunchAgent"
        case .deadline:
            return "守护进程启动后一直未就绪"
        }
    }
}

extension MeshDaemonController {
    static let daemonStartupTimeout: Duration = .seconds(10)

    func waitForDaemonReadiness(
        observing handle: SpawnedDaemonHandle?,
        replacing previousSocket: AirTTYControlSocketIdentity? = nil,
        starting launchAgent: DaemonLaunchAgentController? = nil,
        until deadline: ContinuousClock.Instant
    ) async throws -> MeshDaemonStatus {
        let path = controlSocketPath
        let ipc = client
        let clock = ContinuousClock()
        let result = await withTaskGroup(of: Result<MeshDaemonStatus, any Error>.self) { group in
            group.addTask {
                do {
                    if let launchAgent {
                        let started = await launchAgent.requestStartIfBundled()
                        try Task.checkCancellation()
                        guard started else { return .failure(AirTTYDaemonStartupError.launchAgentUnavailable) }
                    }
                    try await AirTTYControlSocketIdentity.waitForAppearance(path: path, replacing: previousSocket)
                } catch {
                    return .failure(error)
                }

                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { return .failure(AirTTYDaemonStartupError.deadline) }
                let parts = remaining.components
                let timeout = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                // netd publishes the socket only after it is listening and secured.
                do {
                    return .success(try await ipc.status(timeout: timeout))
                } catch {
                    if let exit = handle?.exitIfAvailable() {
                        return .failure(AirTTYDaemonStartupError.exited(exit, statusError: error))
                    }
                    return .failure(error)
                }
            }
            if let handle {
                group.addTask {
                    var iterator = handle.exitEvents().makeAsyncIterator()
                    guard let exit = await iterator.next() else { return .failure(CancellationError()) }
                    return .failure(AirTTYDaemonStartupError.exited(exit))
                }
            }
            group.addTask {
                do {
                    try await clock.sleep(until: deadline)
                    return .failure(AirTTYDaemonStartupError.deadline)
                } catch {
                    return .failure(error)
                }
            }

            defer { group.cancelAll() }
            return await group.next() ?? .failure(CancellationError())
        }
        return try result.get()
    }
}
#endif
