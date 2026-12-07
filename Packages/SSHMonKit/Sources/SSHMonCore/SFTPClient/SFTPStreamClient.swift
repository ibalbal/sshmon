import CryptoKit
import Darwin
import Foundation

public struct SFTPServerLimits: Equatable, Sendable {
    public let maxPacketLength: UInt64
    public let maxReadLength: UInt64
    public let maxWriteLength: UInt64
    public let maxOpenHandles: UInt64

    public init(
        maxPacketLength: UInt64,
        maxReadLength: UInt64,
        maxWriteLength: UInt64,
        maxOpenHandles: UInt64
    ) {
        self.maxPacketLength = maxPacketLength
        self.maxReadLength = maxReadLength
        self.maxWriteLength = maxWriteLength
        self.maxOpenHandles = maxOpenHandles
    }
}

public struct SFTPTransferMetrics: Equatable, Sendable {
    public let readChunkSize: Int
    public let writeChunkSize: Int
    public let ewmaRTTSeconds: Double
    public let ewmaBandwidthBytesPerSecond: Double
    public let targetWindowBytes: Int
    public let pipelineDepth: Int
}

/// Cross-platform (macOS + iOS) FD-backed SFTP v3 client with OpenSSH `limits@openssh.com`
/// chunk negotiation (up to 256 KiB), BDP-adaptive sliding-window pipelining (up to 8 MiB
/// in-flight), and byte-offset `.sshmon-part-*` interrupted download resume.
public final class SFTPStreamClient: @unchecked Sendable {
    public static let defaultMaxPacketLength: UInt32 = 4 * 1_024 * 1_024
    public static let hardMaxPacketLength: UInt32 = 16 * 1_024 * 1_024
    public static let fallbackReadChunkSize: Int = 32_768
    public static let fallbackWriteChunkSize: Int = 65_536
    public static let maxNegotiatedChunkSize: Int = 262_144 // 256 KiB
    public static let minWindowBytes: Int = 512 * 1_024     // 512 KiB
    public static let highRTTFloorWindowBytes: Int = 4 * 1_024 * 1_024 // 4 MiB floor when RTT >= 60ms
    public static let maxWindowBytes: Int = 8 * 1_024 * 1_024          // 8 MiB ceiling
    public static let minPipelineDepth: Int = 8
    public static let maxPipelineDepthLimit: Int = 128
    public static let maxEditableTextBytes: UInt64 = 512 * 1_024

    static let openRead: UInt32 = 0x0000_0001
    static let openWrite: UInt32 = 0x0000_0002
    static let openAppend: UInt32 = 0x0000_0004
    static let openCreate: UInt32 = 0x0000_0008
    static let openTruncate: UInt32 = 0x0000_0010

    let writeHandle: FileHandle
    let readHandle: FileHandle
    let errorHandle: FileHandle?
    private let livenessCheck: (@Sendable () -> Bool)?
    private let onCloseCallback: (@Sendable () -> Void)?

    let lock = NSLock()
    let writeLock = NSLock()
    var nextRequestID: UInt32 = 1
    var closed = false
    var handlesClosed = false
    var writeClosed = false
    var readerLoopExited = false
    var readHandleClosed = false
    var handshakeCompleted = false
    var supportsPosixRename = false
    var supportsOpenSSHLimits = false
    var serverLimits: SFTPServerLimits?
    var negotiatedMaxPacketLength: UInt32 = defaultMaxPacketLength
    var negotiatedReadChunkSize: Int = fallbackReadChunkSize
    var negotiatedWriteChunkSize: Int = fallbackWriteChunkSize

    // BDP estimator state (guarded by `lock`)
    var ewmaRTTSeconds: Double = 0.025
    var ewmaBandwidthBps: Double = 8 * 1_024 * 1_024 // 8 MiB/s initial seed
    var hasBandwidthSample = false

    var handshakeWaiter: CheckedContinuation<(UInt8, Data), Error>?
    var pendingRequests: [UInt32: CheckedContinuation<(UInt8, Data), Error>] = [:]

    /// Wraps a full-duplex POSIX socketpair descriptor (such as `SMMobile_OpenSFTPFD` on iOS
    /// or `MacInProcessCoreBridge.openSFTPFD` on macOS). Takes ownership of `socketFD`.
    public convenience init(
        socketFD: Int32,
        onClose: (@Sendable () -> Void)? = nil
    ) throws {
        guard socketFD >= 0 else {
            throw SFTPError.localFileError("Invalid SFTP socket file descriptor (\(socketFD)).")
        }
        _ = fcntl(socketFD, F_SETFD, FD_CLOEXEC)
        guard Self.configureSocketNoSigPipe(fd: socketFD) else {
            let err = errno
            Darwin.close(socketFD)
            if err == EINVAL || err == EPIPE || err == ECONNRESET || err == ENOTCONN {
                throw SFTPError.disconnected
            }
            throw SFTPError.localFileError("Failed to enable SO_NOSIGPIPE on SFTP socket (errno \(err)).")
        }
        let writeFD = Darwin.dup(socketFD)
        guard writeFD >= 0 else {
            Darwin.close(socketFD)
            throw SFTPError.localFileError("Failed to duplicate SFTP socket file descriptor.")
        }
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)
        guard Self.configureSocketNoSigPipe(fd: writeFD) else {
            let err = errno
            Darwin.close(writeFD)
            Darwin.close(socketFD)
            if err == EINVAL || err == EPIPE || err == ECONNRESET || err == ENOTCONN {
                throw SFTPError.disconnected
            }
            throw SFTPError.localFileError("Failed to enable SO_NOSIGPIPE on duplicated SFTP socket (errno \(err)).")
        }
        let writeHandle = FileHandle(fileDescriptor: writeFD, closeOnDealloc: true)
        let readHandle = FileHandle(fileDescriptor: socketFD, closeOnDealloc: true)
        self.init(
            writeHandle: writeHandle,
            readHandle: readHandle,
            errorHandle: nil,
            livenessCheck: nil,
            onClose: onClose
        )
    }

    public init(
        writeHandle: FileHandle,
        readHandle: FileHandle,
        errorHandle: FileHandle? = nil,
        livenessCheck: (@Sendable () -> Bool)? = nil,
        onClose: (@Sendable () -> Void)? = nil
    ) {
        self.writeHandle = writeHandle
        self.readHandle = readHandle
        self.errorHandle = errorHandle
        self.livenessCheck = livenessCheck
        self.onCloseCallback = onClose
        guard Self.configureHandleNoSigPipe(fd: writeHandle.fileDescriptor) else {
            // Never write onto a descriptor whose SIGPIPE suppression failed (e.g. Darwin EINVAL on dead AF_UNIX socket).
            self.closed = true
            self.writeClosed = true
            self.readerLoopExited = true
            return
        }
        startReaderLoop()
    }

    /// Connects and completes the SFTP v3 + `limits@openssh.com` handshake over a socketpair FD.
    public static func connect(
        socketFD: Int32,
        onClose: (@Sendable () -> Void)? = nil
    ) async throws -> SFTPStreamClient {
        let client = try SFTPStreamClient(socketFD: socketFD, onClose: onClose)
        do {
            try await client.performHandshake()
            return client
        } catch {
            client.close()
            throw error
        }
    }

    private static func configureSocketNoSigPipe(fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var noSigPipe: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private static func configureHandleNoSigPipe(fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else { return false }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFSOCK {
            return configureSocketNoSigPipe(fd: fd)
        }
        if fileType == S_IFIFO {
            return fcntl(fd, F_SETNOSIGPIPE, 1) == 0
        }
        return true
    }

    public var isConnected: Bool {
        let active = lock.withLock { !closed && handshakeCompleted }
        guard active else { return false }
        if let livenessCheck, !livenessCheck() {
            return false
        }
        return true
    }

    public var negotiatedLimits: SFTPServerLimits? {
        lock.withLock { serverLimits }
    }

    public var effectiveReadChunkSize: Int {
        lock.withLock { negotiatedReadChunkSize }
    }

    public var effectiveWriteChunkSize: Int {
        lock.withLock { negotiatedWriteChunkSize }
    }

    public var transferMetrics: SFTPTransferMetrics {
        lock.withLock { computeTransferMetricsLocked(chunkSize: negotiatedReadChunkSize) }
    }

    public func performHandshake() async throws {
        let hsStartNs = DispatchTime.now().uptimeNanoseconds
        var initWriter = SFTPBufferWriter()
        initWriter.writeUInt32(3)
        let packet = initWriter.framedPacket(type: .initialize)

        let (respType, payload): (UInt8, Data) = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(throwing: SFTPError.disconnected)
                return
            }
            handshakeWaiter = continuation
            lock.unlock()
            do {
                try writeRaw(packet)
            } catch {
                lock.lock()
                let waiter = handshakeWaiter
                handshakeWaiter = nil
                lock.unlock()
                waiter?.resume(throwing: error)
            }
        }

        let hsElapsedSec = max(0.000_5, Double(DispatchTime.now().uptimeNanoseconds &- hsStartNs) / 1_000_000_000.0)

        guard respType == SFTPPacketType.version.rawValue else {
            throw SFTPError.protocolViolation("握手响应类型无效 (\(respType))")
        }
        var reader = SFTPBufferReader(payload)
        let serverVersion = try reader.readUInt32()
        guard serverVersion >= 3 else {
            throw SFTPError.protocolViolation("不支持的远端 SFTP 协议版本 (v\(serverVersion))")
        }
        var posixRename = false
        var limitsSupported = false
        while reader.remaining > 0 {
            guard let extName = try? reader.readString(), let extData = try? reader.readString() else { break }
            if extName == "posix-rename@openssh.com" && extData == "1" {
                posixRename = true
            } else if extName == "limits@openssh.com" && extData == "1" {
                limitsSupported = true
            }
        }
        lock.withLock {
            handshakeCompleted = true
            supportsPosixRename = posixRename
            supportsOpenSSHLimits = limitsSupported
            ewmaRTTSeconds = min(2.0, max(0.001, hsElapsedSec))
        }

        if limitsSupported {
            try? await queryAndApplyOpenSSHLimits()
        }
    }

    private func queryAndApplyOpenSSHLimits() async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString("limits@openssh.com")
        let t0 = DispatchTime.now().uptimeNanoseconds
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .extended))
        let rttSec = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000_000.0
        guard type == SFTPPacketType.extendedReply.rawValue else { return }

        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32() // id
        let maxPacket = try reader.readUInt64()
        let maxRead = try reader.readUInt64()
        let maxWrite = try reader.readUInt64()
        let maxHandles = try reader.readUInt64()
        let limits = SFTPServerLimits(
            maxPacketLength: maxPacket,
            maxReadLength: maxRead,
            maxWriteLength: maxWrite,
            maxOpenHandles: maxHandles
        )
        applyNegotiatedLimits(limits, rttSampleSeconds: rttSec)
    }

    func applyNegotiatedLimits(_ limits: SFTPServerLimits, rttSampleSeconds: Double? = nil) {
        let packetSafePayload: UInt64 = limits.maxPacketLength > 1_024
            ? (limits.maxPacketLength - 1_024)
            : UInt64(Self.fallbackReadChunkSize)
        let rawRead = limits.maxReadLength > 0 ? min(limits.maxReadLength, packetSafePayload) : packetSafePayload
        let rawWrite = limits.maxWriteLength > 0 ? min(limits.maxWriteLength, packetSafePayload) : packetSafePayload

        let clampedRead = max(
            Self.fallbackReadChunkSize,
            min(Self.maxNegotiatedChunkSize, Int(clamping: rawRead))
        )
        let clampedWrite = max(
            Self.fallbackReadChunkSize,
            min(Self.maxNegotiatedChunkSize, Int(clamping: rawWrite))
        )
        let clampedFrameCap: UInt32
        if limits.maxPacketLength > 0 {
            let padded = limits.maxPacketLength.saturatingAdd(4_096)
            clampedFrameCap = min(
                Self.hardMaxPacketLength,
                max(Self.defaultMaxPacketLength, UInt32(clamping: padded))
            )
        } else {
            clampedFrameCap = Self.defaultMaxPacketLength
        }

        lock.withLock {
            serverLimits = limits
            negotiatedReadChunkSize = clampedRead
            negotiatedWriteChunkSize = clampedWrite
            negotiatedMaxPacketLength = clampedFrameCap
            if let rtt = rttSampleSeconds, rtt > 0 {
                ewmaRTTSeconds = ewmaRTTSeconds * 0.6 + min(2.0, rtt) * 0.4
            }
        }
    }

    func recordTransferSample(bytes: Int, durationSeconds: Double) {
        guard bytes > 0, durationSeconds > 0 else { return }
        let clampedDur = max(0.000_2, min(10.0, durationSeconds))
        let instantBps = Double(bytes) / clampedDur
        lock.withLock {
            // Update RTT estimate gently when single-chunk latency reflects path RTT
            if clampedDur < ewmaRTTSeconds {
                ewmaRTTSeconds = ewmaRTTSeconds * 0.8 + clampedDur * 0.2
            } else {
                ewmaRTTSeconds = min(2.0, ewmaRTTSeconds * 0.92 + clampedDur * 0.08)
            }
            if !hasBandwidthSample {
                ewmaBandwidthBps = max(ewmaBandwidthBps, instantBps)
                hasBandwidthSample = true
            } else if instantBps >= ewmaBandwidthBps {
                // Fast ramp-up toward higher link capacity
                ewmaBandwidthBps = ewmaBandwidthBps * 0.55 + instantBps * 0.45
            } else {
                ewmaBandwidthBps = ewmaBandwidthBps * 0.85 + instantBps * 0.15
            }
        }
    }

    /// Seed observed link RTT (in milliseconds) when known from SSH/Mesh ping probes so
    /// high-RTT transcontinental/relay transfers immediately start at full BDP window depth.
    public func hintLinkRTTMilliseconds(_ rttMilliseconds: Int) {
        guard rttMilliseconds > 0 else { return }
        let sec = min(2.0, max(0.001, Double(rttMilliseconds) / 1_000.0))
        lock.withLock {
            ewmaRTTSeconds = sec
        }
    }

    func adaptivePipelineDepth(chunkSize: Int) -> Int {
        lock.withLock {
            computeTransferMetricsLocked(chunkSize: chunkSize).pipelineDepth
        }
    }

    private func computeTransferMetricsLocked(chunkSize: Int) -> SFTPTransferMetrics {
        let safeChunk = max(4_096, chunkSize)
        // Target 2.5x BDP to keep SSH/QUIC send+receive buffers continuously full across jitter.
        let rawBDP = Int((ewmaBandwidthBps * ewmaRTTSeconds * 2.5).rounded(.up))
        let floorBytes = ewmaRTTSeconds >= 0.060 ? Self.highRTTFloorWindowBytes : Self.minWindowBytes
        let windowBytes = min(Self.maxWindowBytes, max(floorBytes, rawBDP))
        let depth = min(
            Self.maxPipelineDepthLimit,
            max(Self.minPipelineDepth, (windowBytes + safeChunk - 1) / safeChunk)
        )
        return SFTPTransferMetrics(
            readChunkSize: negotiatedReadChunkSize,
            writeChunkSize: negotiatedWriteChunkSize,
            ewmaRTTSeconds: ewmaRTTSeconds,
            ewmaBandwidthBytesPerSecond: ewmaBandwidthBps,
            targetWindowBytes: windowBytes,
            pipelineDepth: depth
        )
    }

    public func close() {
        failAllPending(with: SFTPError.disconnected)
        let shouldCloseHandles = lock.withLock { () -> Bool in
            if handlesClosed { return false }
            handlesClosed = true
            return true
        }
        guard shouldCloseHandles else { return }

        // Wake any blocked socket I/O before closing file descriptors so neither Darwin.read nor Darwin.write
        // can race against FD reuse.
        let readFD = readHandle.fileDescriptor
        var readShutdownWokeSocket = false
        if readFD >= 0 {
            let rc = Darwin.shutdown(readFD, SHUT_RDWR)
            let err = errno
            readShutdownWokeSocket = (rc == 0 || err == ENOTCONN || err == EPIPE)
        }
        let writeFD = writeHandle.fileDescriptor
        if writeFD >= 0 && writeFD != readFD {
            _ = Darwin.shutdown(writeFD, SHUT_RDWR)
        }

        // Acquire writeLock before closing writeHandle so concurrent writeRaw() finishes cleanly.
        writeLock.lock()
        writeClosed = true
        try? writeHandle.close()
        writeLock.unlock()

        // For sockets where shutdown() wakes the reader loop, let startReaderLoop()'s defer close readHandle
        // once Darwin.read unwinds; close immediately only if the reader loop already exited or readFD is a pipe.
        let shouldCloseReadNow = lock.withLock { () -> Bool in
            if readHandleClosed { return false }
            if readerLoopExited || !readShutdownWokeSocket {
                readHandleClosed = true
                return true
            }
            return false
        }
        if shouldCloseReadNow, readHandle !== writeHandle {
            try? readHandle.close()
        }
        try? errorHandle?.close()
        onCloseCallback?()
    }

    deinit {
        close()
    }
}

private extension UInt64 {
    func saturatingAdd(_ rhs: UInt64) -> UInt64 {
        let (res, overflow) = addingReportingOverflow(rhs)
        return overflow ? UInt64.max : res
    }
}
