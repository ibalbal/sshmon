#if !SSHMON_MAS
import Darwin
import Foundation
import os
import SSHMonTestSupport

/// The fake netd ended before it wrote the parked handshake.
struct AirTTYSocketPublicationError: Error, Equatable, CustomStringConvertible {
    var code: Int32

    var description: String {
        let why: String
        switch code {
        case 70: why = "could not open the state lock"
        case 71: why = "could not listen"
        case 73: why = "could not rename the socket into place"
        case 74: why = "could not open the publication gate"
        case 75: why = "the state directory lock was held"
        default: why = "exit code \(code)"
        }
        return "fake netd exited before parking the socket publication (\(why))"
    }
}

/// Holds the next fake launch after it is listening and before the public name exists.
/// `release` publishes that name. The child deletes the gate after that one release.
final class AirTTYSocketPublicationHold: @unchecked Sendable {
    private let gate: Int32
    private let parked: Int32
    private let exitPath: String

    init(gate: Int32, parked: Int32, exitPath: String) {
        self.gate = gate
        self.parked = parked
        self.exitPath = exitPath
    }

    deinit {
        if gate >= 0 { Darwin.close(gate) }
        if parked >= 0 { Darwin.close(parked) }
    }

    /// Waits until the child has the state lock and is listening, or fails at once if it exits first.
    /// The deadline and cancellation match `nextAirTTYTestEvent`.
    func waitUntilParked() async throws {
        let parkedFD = parked
        let exitPath = exitPath
        let (events, continuation) = AsyncStream<Result<Void, AirTTYSocketPublicationError>>.makeStream()
        let once = OSAllocatedUnfairLock(initialState: false)
        let publish: @Sendable (Result<Void, AirTTYSocketPublicationError>) -> Void = { result in
            let first = once.withLock { (flag: inout Bool) -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard first else { return }
            continuation.yield(result)
            continuation.finish()
        }
        let directory = Darwin.open((exitPath as NSString).deletingLastPathComponent, O_EVTONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let queue = DispatchQueue(label: "airtty.socket-publication-hold")
        let readSource = DispatchSource.makeReadSource(fileDescriptor: parkedFD, queue: queue)
        let dirSource = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directory, eventMask: .write, queue: queue)
        let look: @Sendable () -> Void = {
            var buffer = [UInt8](repeating: 0, count: 32)
            let n = Darwin.read(parkedFD, &buffer, buffer.count)
            if n > 0 {
                publish(.success(()))
                return
            }
            if let code = Self.exitCode(at: exitPath) {
                publish(.failure(AirTTYSocketPublicationError(code: code)))
            }
        }
        readSource.setEventHandler(handler: look)
        dirSource.setEventHandler(handler: look)
        dirSource.setCancelHandler { _ = Darwin.close(directory) }
        readSource.activate()
        dirSource.activate()
        queue.async(execute: look)
        defer {
            readSource.cancel()
            dirSource.cancel()
            continuation.finish()
        }
        let result = try await withAirTTYTestDeadline(
            "successor parked with the state lock",
            timeout: airTTYRealProcessTestHangLimit,
            unblock: { continuation.finish() }
        ) {
            for await event in events {
                try Task.checkCancellation()
                return event
            }
            try Task.checkCancellation()
            throw AirTTYTestWaitError.streamFinished(label: "successor parked with the state lock")
        }
        try result.get()
    }

    func release() {
        var byte: UInt8 = 10
        _ = Darwin.write(gate, &byte, 1)
    }

    private static func exitCode(at path: String) -> Int32? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var buffer = [UInt8](repeating: 0, count: 32)
        let n = Darwin.read(fd, &buffer, buffer.count)
        guard n > 0 else { return nil }
        let text = String(decoding: buffer.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return Int32(text)
    }
}
#endif
