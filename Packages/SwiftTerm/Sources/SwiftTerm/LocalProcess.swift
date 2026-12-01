//
//  LocalProcess.swift
//  
// This file contains the supporting infrastructure to run local processes that can be connected
// to a Termianl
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
#if false //canImport(Subprocess)
import Subprocess
import System
#endif

/// Delegate that is invoked by the ``LocalProcess`` class in response to various
/// process-related events.
public protocol LocalProcessDelegate: AnyObject {
    /// This method is invoked on the delegate when the process has exited
    /// - Parameter source: the local process that terminated
    /// - Parameter exitCode: the exit code returned by the process, or nil if this was an error caused during the IO reading/writing
    func processTerminated (_ source: LocalProcess, exitCode: Int32?)
    
    /// This method is invoked when data has been received from the local process that should be send to the terminal for processing.
    func dataReceived (slice: ArraySlice<UInt8>)

    /// This method should return the window size to report to the local process.
    func getWindowSize () -> winsize
}

/**
 * This class provides the capabilities to launch a local Unix process, and connect it to a `Terminal`
 * class or subclass.
 *
 * The `MacLocalTerminalView` is an example of this, it is a subclass of the
 * `MacTerminalView` NSView, and it connects that view to the local system, providing a complete
 * terminal emulator connected to running local commands.
 *
 * When you create an instance of `LocalProcess`, you provide a delegate that is used to notify
 * your application when data is received from the lcoal process, to request the desired window size
 * that you would like to give to the child process, and when the process terminates.
 *
 * Once you create this instance, you can start a child process by calling the `startProcess` method
 * which will start the process.   You can then send data to this underlying process using the
 * `send(data:)` method, and you will receive the output on the provided delegate with the
 * `dataReceived(slice:)` method.
 *
 * Received data is dispatched via the queue that you provide in the LocalProcess constructor, if none
 * is provided, this will default to `DispatchQueue.main`.  Generally, this is a good default, but if you
 * have your own main loop or a different dispatching system, you will need to pass your own (for example,
 * the `HeadlessTerminal` implementation in the test suite does this.
 *
 * The `terminate` call will send the `SIGTERM` signal to the child process.
 *
 * The `shellPid` property has the PID for the child process, and this can be used to send signals
 * to it using the `kill` API.
 *
 * The `childfd` property has the Unix file descriptor for the primary side of the created pseudo-terminal.
 *
 * This implementation uses swift-subprocess with openpty/login_tty for pseudo-terminal support.
 */
public class LocalProcess {
    let readSize = 128*1024
    
    /* The file descriptor used to communicate with the child process */
    public private(set) var childfd: Int32 = -1
    
    /* The PID of our subprocess */
    public private(set) var shellPid: pid_t = 0
    var debugIO = false
    
    /* number of sent requests */
    var sendCount = 0
    var total = 0

    weak var delegate: LocalProcessDelegate?
    
    // Queue used to send the data received from the local process
    var dispatchQueue: DispatchQueue
    
    // The queue we use to read, it feels more interactive if we
    // read here and then post to the main thread.   Otherwise it feels
    // chunky.
    var readQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let writeLock = NSLock()
    private var pendingWriteChunks: [[UInt8]] = []
    private var writeDrainScheduled = false
    
    var io: DispatchIO?
    private var readSource: DispatchSourceRead?
    private var readSourceSuspended = false

    private let usesMainQueue: Bool
    private let maxCoalescedDeliveryBytes = 262_144
    private let maxPendingReadBytes = 2 * 1024 * 1024
    private let lowWaterPendingReadBytes = 512 * 1024
    private let pendingTimeSliceNs: UInt64 = 8_000_000
    private var pendingBytes: [UInt8] = []
    private var pendingReadOffset: Int = 0
    private var pendingScheduled = false
    private let pendingLock = NSLock()
    
    #if false //canImport(Subprocess)
    // Swift Subprocess related properties
    private var subprocessTask: Task<Void, Error>?
    private var masterFd: Int32 = -1
    private var slaveFd: Int32 = -1
    #endif
    
    /**
     * Initializes the LocalProcess runner and communication with the host happens via the provided
     * `LocalProcessDelegate` instance.
     * - Parameter delegate: the delegate that will receive events or request data from your application
     * - Parameter dispatchQueue: this is the queue that will be used to post data received from the
     * child process when calling the `send(dataReceived:)` delegate method.  If the value provided is `nil`,
     * then this will default to `DispatchQueue.main`
     */
    public init (delegate: LocalProcessDelegate, dispatchQueue: DispatchQueue? = nil)
    {
        self.delegate = delegate
        self.dispatchQueue = dispatchQueue ?? DispatchQueue.main
        self.readQueue = DispatchQueue(label: "SwiftTerm.LocalProcess.read", qos: .userInteractive)
        self.writeQueue = DispatchQueue(label: "SwiftTerm.LocalProcess.write", qos: .userInteractive)
        self.usesMainQueue = self.dispatchQueue === DispatchQueue.main
    }

    private func suspendReadSourceLocked() {
        guard !readSourceSuspended, let source = readSource else { return }
        readSourceSuspended = true
        source.suspend()
    }

    private func resumeReadSourceLocked() {
        guard readSourceSuspended, let source = readSource else {
            readSourceSuspended = false
            return
        }
        readSourceSuspended = false
        source.resume()
    }

    private func cancelReadSourceSafely() {
        pendingLock.lock()
        let source = readSource
        let wasSuspended = readSourceSuspended
        readSource = nil
        readSourceSuspended = false
        pendingLock.unlock()

        if let source {
            if wasSuspended {
                source.resume()
            }
            source.cancel()
        }
    }

    private func enqueueReceivedData(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        pendingLock.lock()
        if pendingReadOffset > 0 && pendingReadOffset >= pendingBytes.count {
            pendingBytes.removeAll(keepingCapacity: true)
            pendingReadOffset = 0
        } else if pendingReadOffset >= 65_536 && pendingReadOffset * 2 >= pendingBytes.count {
            pendingBytes.removeFirst(pendingReadOffset)
            pendingReadOffset = 0
        }
        pendingBytes.append(contentsOf: bytes)
        let unread = pendingBytes.count - pendingReadOffset
        if unread >= maxPendingReadBytes {
            suspendReadSourceLocked()
        }
        let shouldSchedule = !pendingScheduled
        if shouldSchedule {
            pendingScheduled = true
        }
        pendingLock.unlock()
        if shouldSchedule {
            dispatchQueue.async { [weak self] in
                self?.drainReceivedData()
            }
        }
    }

    private func drainReceivedData() {
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            let batch: [UInt8]
            pendingLock.lock()
            let available = pendingBytes.count - pendingReadOffset
            if available > 0 {
                let take = min(available, maxCoalescedDeliveryBytes)
                batch = Array(pendingBytes[pendingReadOffset..<(pendingReadOffset + take)])
                pendingReadOffset += take
                if pendingReadOffset >= pendingBytes.count {
                    pendingBytes.removeAll(keepingCapacity: true)
                    pendingReadOffset = 0
                }
                let remaining = pendingBytes.count - pendingReadOffset
                if readSourceSuspended && remaining <= lowWaterPendingReadBytes {
                    resumeReadSourceLocked()
                }
            } else {
                pendingBytes.removeAll(keepingCapacity: true)
                pendingReadOffset = 0
                pendingScheduled = false
                if readSourceSuspended {
                    resumeReadSourceLocked()
                }
                pendingLock.unlock()
                return
            }
            pendingLock.unlock()

            delegate?.dataReceived(slice: batch[...])

            if DispatchTime.now().uptimeNanoseconds - start >= pendingTimeSliceNs {
                dispatchQueue.async { [weak self] in
                    self?.drainReceivedData()
                }
                return
            }
        }
    }

    private func flushPendingReceivedDataSynchronously() {
        while true {
            let batch: [UInt8]
            pendingLock.lock()
            let available = pendingBytes.count - pendingReadOffset
            if available > 0 {
                let take = min(available, maxCoalescedDeliveryBytes)
                batch = Array(pendingBytes[pendingReadOffset..<(pendingReadOffset + take)])
                pendingReadOffset += take
                if pendingReadOffset >= pendingBytes.count {
                    pendingBytes.removeAll(keepingCapacity: true)
                    pendingReadOffset = 0
                }
            } else {
                pendingBytes.removeAll(keepingCapacity: true)
                pendingReadOffset = 0
                pendingScheduled = false
                if readSourceSuspended {
                    resumeReadSourceLocked()
                }
                pendingLock.unlock()
                return
            }
            pendingLock.unlock()
            delegate?.dataReceived(slice: batch[...])
        }
    }
    
    /**
     * Sends the array slice to the local process. When no write backlog is queued, performs an
     * immediate non-blocking `write` on the caller thread to avoid an async queue hop per keystroke,
     * falling back to the serial `writeQueue` for partial/EAGAIN writes while preserving strict FIFO order.
     * - Parameter data: The range of bytes to send to the child process
     */
    public func send (data: ArraySlice<UInt8>)
    {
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
            // Fast path: PTY master fd is O_NONBLOCK, so single-keystroke writes complete
            // synchronously in microseconds without a GCD thread hop.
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
                    print ("[SEND-\(copy)] direct write completed bytes=\(total)")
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
            print ("[SEND-\(copy)] Queuing \(data.count) bytes to client")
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
                            print ("Error writing data to the child, errno=\(err)")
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
    
    /* Used to generate the next file name counter */
    var logFileCounter = 0
    
    #if false //canImport(Subprocess)
    // Create pseudo-terminal pair using openpty
    private func createPseudoTerminal() throws -> (master: Int32, slave: Int32) {
        var master: Int32 = -1
        var slave: Int32 = -1
        
        let result = openpty(&master, &slave, nil, nil, nil)
        guard result == 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
        
        return (master: master, slave: slave)
    }
    
    // Set up login tty for the slave side
    private func setupLoginTty(slaveFd: Int32) throws {
        let result = login_tty(slaveFd)
        guard result == 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
    }
    #endif

    func childStopped(cancelProcessMonitor: Bool = true) {
        running = false
#if os(macOS)
        if cancelProcessMonitor {
            childMonitor?.cancel()
            childMonitor = nil
        }
#endif
    }

    /* Total number of bytes read */
    var totalRead = 0

    private func handleReadablePTY(fd: Int32) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 65_536) { scratch in
            guard let base = scratch.baseAddress else { return }
            let capacity = scratch.count
            var aggregated: [UInt8] = []

            while running && childfd == fd {
                #if canImport(Darwin)
                let n = Darwin.read(fd, base, capacity)
                #else
                let n = Glibc.read(fd, base, capacity)
                #endif
                if n > 0 {
                    aggregated.append(contentsOf: UnsafeBufferPointer(start: base, count: n))
                    if aggregated.count >= readSize {
                        break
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
                // EIO or EBADF when slave side closes PTY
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
        if debugIO {
            totalRead += bytes.count
            print ("[READ] count=\(bytes.count) received from host total=\(totalRead)")
        }
        if let dir = loggingDir {
            let path = dir + "/log-\(logFileCounter)"
            do {
                try Data(bytes).write(to: URL(fileURLWithPath: path))
                logFileCounter += 1
            } catch {
                print ("Got error while logging data dump to \(path): \(error)")
            }
        }
        if usesMainQueue {
            enqueueReceivedData(bytes)
        } else {
            dispatchQueue.sync {
                self.delegate?.dataReceived(slice: bytes[...])
            }
        }
    }

    private func handlePTYReadEOF() {
        childfd = -1
        if running {
            childStopped(cancelProcessMonitor: false)
        }
        cancelReadSourceSafely()
    }

    func childProcessRead (done: Bool, data: DispatchData?, errno: Int32) {
        guard let data else {
            if done, running {
                io?.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
            }
            return
        }
        if data.count == 0 {
            if errno != 0 {
                handlePTYReadEOF()
            } else if done, running {
                io?.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
            }
            return
        }
        var b: [UInt8] = Array(repeating: 0, count: data.count)
        b.withUnsafeMutableBufferPointer { ptr in
            _ = data.copyBytes(to: ptr)
        }
        deliverReadBytes(b)
        if done, running {
            io?.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
        }
    }

#if os(macOS)
    var childMonitor: DispatchSourceProcess?
#endif

    deinit {
        cancelReadSourceSafely()
#if os(macOS)
        childMonitor?.cancel()
        childMonitor = nil
#endif
    }

    func processTerminated ()
    {
        flushPendingReceivedDataSynchronously()
        var n: Int32 = 0
        waitpid (shellPid, &n, WNOHANG)
        delegate?.processTerminated(self, exitCode: n)
        childStopped()
    }

    /// Indicates if the child process is currently running
    public private(set) var running: Bool = false
    
    /**
     * Launches a child process inside a pseudo-terminal
     * - Parameter executable: The executable to launch inside the pseudo terminal, defaults to /bin/bash
     * - Parameter args: an array of strings that is passed as the arguments to the underlying process
     * - Parameter environment: an array of environment variables to pass to the child process, if this is null, this picks a good set of defaults from `Terminal.getEnvironmentVariables`.
     * - Parameter execName: If provided, this is used as the Unix argv[0] parameter, otherwise, the executable is used as the args [0], this is used when the intent is to set a different process name than the file that backs it.
     */
    public func startProcess(executable: String = "/bin/bash", args: [String] = [], environment: [String]? = nil, execName: String? = nil, currentDirectory: String? = nil)
     {
        if running {
            return
        }
        
        #if false //canImport(Subprocess)
        startProcessWithSubprocess(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        #else
        startProcessWithForkpty(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        #endif
    }
    
    #if false //canImport(Subprocess)
    private func startProcessWithSubprocess(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        do {
            var size = delegate?.getWindowSize () ?? winsize()
            
            // Create pseudo-terminal pair using openpty
            let (master, slave) = try createPseudoTerminal()
            self.masterFd = master
            self.slaveFd = slave
            self.childfd = master
            
            // Set window size on the master fd
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: master, windowSize: &size)
            
            // Prepare environment
            var env: [String: String] = [:]
            let envArray = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
            for envVar in envArray {
                let components = envVar.split(separator: "=", maxSplits: 1)
                if components.count == 2 {
                    env[String(components[0])] = String(components[1])
                }
            }
            
            // Create FileDescriptor instances for swift-subprocess
            let slaveFileDescriptor = System.FileDescriptor(rawValue: slave)
            
            // Mark as running and set up I/O for reading from master fd first
            running = true
            // Capture FD values for cleanup handler to close them safely after DispatchIO is done
            let masterToClose = master
            let slaveToClose = slave
            io = DispatchIO(type: .stream, fileDescriptor: master, queue: dispatchQueue, cleanupHandler: { _ in
                // Close file descriptors after DispatchIO has finished with them
                // This prevents EV_VANISHED crash by ensuring proper cleanup order
                close(masterToClose)
                close(slaveToClose)
            })
            guard let io else {
                return
            }
            io.setLimit(lowWater: 1)
            io.setLimit(highWater: readSize)
            io.read(offset: 0, length: readSize, queue: readQueue, ioHandler: childProcessRead)
            
            // Start subprocess with swift-subprocess asynchronously
            Task {
                do {
                    // Start subprocess with swift-subprocess, using the slave side of the pty
                    // The subprocess will automatically handle the pseudo-terminal setup when using FileDescriptor I/O
                    var options = PlatformOptions()
                    options.preSpawnProcessConfigurator = { spawnAttr, fileAttr in
                        var flags: Int16 = 0
                        posix_spawnattr_getflags(&spawnAttr, &flags)
                        posix_spawnattr_setflags(&spawnAttr, flags | Int16(POSIX_SPAWN_SETSID))
                        
                    }
                    let result = try await Subprocess.run(
                        .name(executable),
                        arguments: Arguments(executablePathOverride: execName ?? executable, remainingValues: Array(args)),
                        environment: .custom(Dictionary(uniqueKeysWithValues: env.map { (Environment.Key(stringLiteral: $0.key), $0.value) })),
                        workingDirectory: currentDirectory.map { System.FilePath($0) },
                        platformOptions: options,
                        input: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: true),
                        output: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: false),
                        error: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: false)
                    )
                    
                    // Process completed
                    await MainActor.run {
                        childStopped()
                        let exitCode: Int32?
                        switch result.terminationStatus {
                        case .exited(let code):
                            exitCode = code
                        default:
                            exitCode = nil
                        }
                        self.delegate?.processTerminated(self, exitCode: exitCode)
                    }

                } catch {
                    await MainActor.run {
                        childStopped()
                        self.delegate?.processTerminated(self, exitCode: nil)
                    }
                    print("Failed to start process with swift-subprocess: \(error)")
                }
            }
            
        } catch {
            childStopped()
            delegate?.processTerminated(self, exitCode: nil)
            print("Failed to create pseudo-terminal: \(error)")
        }
    }
    #endif
    
    private func startProcessWithForkpty(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        var size = delegate?.getWindowSize () ?? winsize()
    
        var shellArgs = args
        if let firstArgName = execName {
            shellArgs.insert (firstArgName, at: 0)
        } else {
            shellArgs.insert(executable, at: 0)
        }
        
        var env: [String]
        if environment == nil {
            env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        } else {
            env = environment!
        }

        if let (shellPid, childfd) = PseudoTerminalHelpers.fork(andExec: executable, args: shellArgs, env: env, currentDirectory: currentDirectory, desiredWindowSize: &size) {
#if os(macOS)
            childMonitor = DispatchSource.makeProcessSource(identifier: shellPid, eventMask: .exit, queue: dispatchQueue)
            if let cm = childMonitor {
                if #available(macOS 10.12, *) {
                    cm.activate()
                } else {
                    // Fallback on earlier versions
                }
                cm.setEventHandler(handler: { [weak self] in self?.processTerminated () })
            }
#endif
            running = true
            self.childfd = childfd
            self.shellPid = shellPid
            let currentFlags = fcntl(childfd, F_GETFL)
            if currentFlags != -1 {
                _ = fcntl(childfd, F_SETFL, currentFlags | O_NONBLOCK)
            }
            // Capture FD value for cancel handler to close it safely after kqueue registration ends
            let fdToClose = childfd
            let source = DispatchSource.makeReadSource(fileDescriptor: childfd, queue: readQueue)
            source.setEventHandler { [weak self] in
                self?.handleReadablePTY(fd: fdToClose)
            }
            source.setCancelHandler {
                close(fdToClose)
            }
            pendingLock.lock()
            self.readSource = source
            self.readSourceSuspended = false
            pendingLock.unlock()
            source.resume()
        }
    }

    public func terminate()
    {
        #if false //canImport(Subprocess)
        if let task = subprocessTask {
            task.cancel()
            subprocessTask = nil
        }

        // Set FD markers to -1 (actual FDs are closed by DispatchIO cleanup handler)
        masterFd = -1
        slaveFd = -1
        #endif

        cancelReadSourceSafely()
        io?.close()
        io = nil
        childfd = -1

        pendingLock.lock()
        pendingBytes.removeAll(keepingCapacity: false)
        pendingReadOffset = 0
        pendingScheduled = false
        pendingLock.unlock()

        writeLock.lock()
        pendingWriteChunks.removeAll(keepingCapacity: false)
        writeDrainScheduled = false
        writeLock.unlock()

        if shellPid != 0 {
            kill(shellPid, SIGTERM)
        }

        childStopped()
    }
    
    var loggingDir: String? = nil
    
    /**
     * Use this method to toggle the logging of data coming from the host, or pass nil to stop
     * - Parameter directory: location where the log files will be stored.
     */
    public func setHostLogging (directory: String?)
    {
        loggingDir = directory
    }
}
#endif

