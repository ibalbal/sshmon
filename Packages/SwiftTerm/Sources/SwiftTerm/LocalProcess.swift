//
//  LocalProcess.swift
//
//  Supporting infrastructure to run local Unix processes connected to a `HeadlessTerminal`.
//  Production macOS terminals are hosted by netd; this class performs minimal direct forwarding
//  without a private output coalescer.
//
//  Created by Miguel de Icaza on 4/5/20.
//
#if !os(iOS) && !os(Windows)
import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Delegate that is invoked by the ``LocalProcess`` class in response to various
/// process-related events.
public protocol LocalProcessDelegate: AnyObject {
    /// This method is invoked on the delegate when the process has exited
    /// - Parameter source: the local process that terminated
    /// - Parameter exitCode: the exit code returned by the process, or nil if this was an error caused during the IO reading/writing
    func processTerminated(_ source: LocalProcess, exitCode: Int32?)

    /// This method is invoked when data has been received from the local process that should be sent to the terminal for processing.
    func dataReceived(slice: ArraySlice<UInt8>)

    /// This method should return the window size to report to the local process.
    func getWindowSize() -> winsize
}

/// Launches a local Unix process inside a pseudo-terminal and forwards its I/O directly to `delegate`.
public class LocalProcess {
    let readSize = 128 * 1024

    /// The file descriptor used to communicate with the child process.
    public private(set) var childfd: Int32 = -1

    /// The PID of our subprocess.
    public private(set) var shellPid: pid_t = 0
    var debugIO = false

    var sendCount = 0
    var total = 0
    var totalRead = 0
    var logFileCounter = 0

    weak var delegate: LocalProcessDelegate?

    var dispatchQueue: DispatchQueue
    var readQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let writeLock = NSLock()
    private var pendingWriteChunks: [[UInt8]] = []
    private var writeDrainScheduled = false

    private let readSourceLock = NSLock()
    private var readSource: DispatchSourceRead?

    #if os(macOS)
    var childMonitor: DispatchSourceProcess?
    #endif

    /// Indicates if the child process is currently running.
    public private(set) var running: Bool = false

    var loggingDir: String?

    public init(delegate: LocalProcessDelegate, dispatchQueue: DispatchQueue? = nil) {
        self.delegate = delegate
        self.dispatchQueue = dispatchQueue ?? DispatchQueue.main
        self.readQueue = DispatchQueue(label: "SwiftTerm.LocalProcess.read", qos: .userInteractive)
        self.writeQueue = DispatchQueue(label: "SwiftTerm.LocalProcess.write", qos: .userInteractive)
    }

    deinit {
        cancelReadSourceSafely()
        #if os(macOS)
        childMonitor?.cancel()
        childMonitor = nil
        #endif
    }

    private func cancelReadSourceSafely() {
        readSourceLock.lock()
        let source = readSource
        readSource = nil
        readSourceLock.unlock()
        source?.cancel()
    }

    /// Sends the array slice to the local process with an immediate non-blocking write fast path
    /// and FIFO serial `writeQueue` fallback on partial / `EAGAIN` writes.
    public func send(data: ArraySlice<UInt8>) {
        guard running, !data.isEmpty else {
            return
        }
        let copy = sendCount
        sendCount += 1
        let fd = childfd
        guard fd >= 0 else { return }

        writeLock.lock()
        let canWriteDirectly = pendingWriteChunks.isEmpty && !writeDrainScheduled
        if canWriteDirectly {
            var written = 0
            let totalBytes = data.count
            data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                while written < totalBytes {
                    #if canImport(Darwin)
                    let n = Darwin.write(fd, base.advanced(by: written), totalBytes - written)
                    #else
                    let n = Glibc.write(fd, base.advanced(by: written), totalBytes - written)
                    #endif
                    if n > 0 {
                        written += n
                        continue
                    }
                    if n == -1 && errno == EINTR {
                        continue
                    }
                    break
                }
            }
            total += written
            if written >= totalBytes {
                writeLock.unlock()
                if debugIO {
                    print("[SEND-\(copy)] direct write completed bytes=\(total)")
                }
                return
            }
            let remainingStart = data.index(data.startIndex, offsetBy: written)
            pendingWriteChunks.append(Array(data[remainingStart...]))
            writeDrainScheduled = true
            writeLock.unlock()
            scheduleWriteDrain(fd: fd)
            return
        }

        pendingWriteChunks.append(Array(data))
        let shouldSchedule = !writeDrainScheduled
        if shouldSchedule {
            writeDrainScheduled = true
        }
        writeLock.unlock()
        if debugIO {
            print("[SEND-\(copy)] Queuing \(data.count) bytes to client")
        }
        if shouldSchedule {
            scheduleWriteDrain(fd: fd)
        }
    }

    private func scheduleWriteDrain(fd: Int32) {
        writeQueue.async { [weak self] in
            self?.drainPendingWrites(expectedFD: fd)
        }
    }

    private func drainPendingWrites(expectedFD fd: Int32) {
        while true {
            writeLock.lock()
            guard running, childfd == fd else {
                pendingWriteChunks.removeAll(keepingCapacity: false)
                writeDrainScheduled = false
                writeLock.unlock()
                return
            }
            guard !pendingWriteChunks.isEmpty else {
                writeDrainScheduled = false
                writeLock.unlock()
                return
            }
            let payload = pendingWriteChunks.removeFirst()
            writeLock.unlock()

            var writeFailed = false
            payload.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                let totalBytes = rawBuffer.count
                while written < totalBytes {
                    #if canImport(Darwin)
                    let n = Darwin.write(fd, base.advanced(by: written), totalBytes - written)
                    #else
                    let n = Glibc.write(fd, base.advanced(by: written), totalBytes - written)
                    #endif
                    if n > 0 {
                        written += n
                        continue
                    }
                    if n == -1 {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                            _ = poll(&pfd, 1, 50)
                            if self.running && self.childfd == fd {
                                continue
                            }
                        }
                        if self.debugIO {
                            print("Error writing data to the child, errno=\(err)")
                        }
                        writeFailed = true
                    }
                    break
                }
                self.writeLock.lock()
                self.total += written
                self.writeLock.unlock()
            }
            if writeFailed {
                writeLock.lock()
                pendingWriteChunks.removeAll(keepingCapacity: false)
                writeDrainScheduled = false
                writeLock.unlock()
                return
            }
        }
    }

    func childStopped(cancelProcessMonitor: Bool = true) {
        running = false
        #if os(macOS)
        if cancelProcessMonitor {
            childMonitor?.cancel()
            childMonitor = nil
        }
        #endif
    }

    private func handleReadablePTY(fd: Int32, drainingForExit: Bool = false) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 65_536) { scratch in
            guard let base = scratch.baseAddress else { return }
            let capacity = scratch.count
            var aggregated: [UInt8] = []

            while (running || drainingForExit) && childfd == fd {
                #if canImport(Darwin)
                let n = Darwin.read(fd, base, capacity)
                #else
                let n = Glibc.read(fd, base, capacity)
                #endif
                if n > 0 {
                    aggregated.append(contentsOf: UnsafeBufferPointer(start: base, count: n))
                    if aggregated.count >= readSize {
                        deliverReadBytes(aggregated)
                        aggregated.removeAll(keepingCapacity: true)
                        if !drainingForExit {
                            return
                        }
                    }
                    continue
                }
                if n == 0 {
                    if !aggregated.isEmpty {
                        deliverReadBytes(aggregated)
                        aggregated.removeAll(keepingCapacity: true)
                    }
                    handlePTYReadEOF()
                    return
                }
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                if !aggregated.isEmpty {
                    deliverReadBytes(aggregated)
                    aggregated.removeAll(keepingCapacity: true)
                }
                handlePTYReadEOF()
                return
            }

            if !aggregated.isEmpty {
                deliverReadBytes(aggregated)
            }
        }
    }

    private func deliverReadBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if debugIO {
            totalRead += bytes.count
            print("[READ] count=\(bytes.count) received from host total=\(totalRead)")
        }
        if let dir = loggingDir {
            let path = dir + "/log-\(logFileCounter)"
            do {
                try Data(bytes).write(to: URL(fileURLWithPath: path))
                logFileCounter += 1
            } catch {
                print("Got error while logging data dump to \(path): \(error)")
            }
        }
        dispatchQueue.async { [weak self] in
            self?.delegate?.dataReceived(slice: bytes[...])
        }
    }

    private func handlePTYReadEOF() {
        childfd = -1
        if running {
            childStopped(cancelProcessMonitor: false)
        }
        cancelReadSourceSafely()
    }

    private func processTerminatedOnReadQueue() {
        let fd = childfd
        if fd >= 0 {
            handleReadablePTY(fd: fd, drainingForExit: true)
        }
        var status: Int32 = 0
        waitpid(shellPid, &status, WNOHANG)
        childStopped()
        cancelReadSourceSafely()
        dispatchQueue.async { [weak self] in
            guard let self else { return }
            self.delegate?.processTerminated(self, exitCode: status)
        }
    }

    /// Launches a child process inside a pseudo-terminal.
    public func startProcess(
        executable: String = "/bin/bash",
        args: [String] = [],
        environment: [String]? = nil,
        execName: String? = nil,
        currentDirectory: String? = nil
    ) {
        if running {
            return
        }
        var size = delegate?.getWindowSize() ?? winsize()
        var shellArgs = args
        if let firstArgName = execName {
            shellArgs.insert(firstArgName, at: 0)
        } else {
            shellArgs.insert(executable, at: 0)
        }
        let env = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")

        if let (shellPid, childfd) = PseudoTerminalHelpers.fork(
            andExec: executable,
            args: shellArgs,
            env: env,
            currentDirectory: currentDirectory,
            desiredWindowSize: &size
        ) {
            running = true
            self.childfd = childfd
            self.shellPid = shellPid
            let currentFlags = fcntl(childfd, F_GETFL)
            if currentFlags != -1 {
                _ = fcntl(childfd, F_SETFL, currentFlags | O_NONBLOCK)
            }
            let fdToClose = childfd
            let source = DispatchSource.makeReadSource(fileDescriptor: childfd, queue: readQueue)
            source.setEventHandler { [weak self] in
                self?.handleReadablePTY(fd: fdToClose)
            }
            source.setCancelHandler {
                close(fdToClose)
            }
            readSourceLock.lock()
            self.readSource = source
            readSourceLock.unlock()
            source.resume()

            #if os(macOS)
            let monitor = DispatchSource.makeProcessSource(identifier: shellPid, eventMask: .exit, queue: readQueue)
            monitor.setEventHandler { [weak self] in
                self?.processTerminatedOnReadQueue()
            }
            childMonitor = monitor
            monitor.activate()
            #endif
        }
    }

    public func terminate() {
        cancelReadSourceSafely()
        childfd = -1

        writeLock.lock()
        pendingWriteChunks.removeAll(keepingCapacity: false)
        writeDrainScheduled = false
        writeLock.unlock()

        if shellPid != 0 {
            kill(shellPid, SIGTERM)
        }

        childStopped()
    }

    public func setHostLogging(directory: String?) {
        loggingDir = directory
    }
}
#endif
