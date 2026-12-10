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

/// Cross-platform SFTP v3 over a connection handle, with OpenSSH limits negotiation
/// and a delay-controlled byte window shared by uploads and downloads.
public final class SFTPStreamClient: @unchecked Sendable {
    public static let defaultMaxPacketLength: UInt32 = 4 * 1_024 * 1_024
    public static let hardMaxPacketLength: UInt32 = 16 * 1_024 * 1_024
    public static let fallbackReadChunkSize: Int = 32_768
    public static let fallbackWriteChunkSize: Int = 65_536
    public static let maxNegotiatedChunkSize: Int = 262_144
    public static let maxEditableTextBytes: UInt64 = 512 * 1_024

    static let openRead: UInt32 = 0x0000_0001
    static let openWrite: UInt32 = 0x0000_0002
    static let openAppend: UInt32 = 0x0000_0004
    static let openCreate: UInt32 = 0x0000_0008
    static let openTruncate: UInt32 = 0x0000_0010

    let handle: any SFTPHandle
    let requests: AirTTYSFTPRequestQueue
    let lock = NSLock()
    var nextRequestID: UInt32 = 1
    var handshakeCompleted = false
    var supportsPosixRename = false
    var serverLimits: SFTPServerLimits?
    var negotiatedMaxPacketLength: UInt32 = defaultMaxPacketLength
    var negotiatedReadChunkSize: Int = fallbackReadChunkSize
    var negotiatedWriteChunkSize: Int = fallbackWriteChunkSize

    public convenience init(handle: any SFTPHandle) {
        self.init(handle: handle, delay: AirTTYSFTPDelayController())
    }

    init(handle: any SFTPHandle, delay: AirTTYSFTPDelayController) {
        self.handle = handle
        self.requests = AirTTYSFTPRequestQueue(handle: handle, delay: delay)
        startReaderLoop()
    }

    public var isConnected: Bool {
        requests.isOpen && lock.withLock { handshakeCompleted }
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

    public func performHandshake() async throws {
        var initWriter = SFTPBufferWriter()
        initWriter.writeUInt32(3)
        let (respType, payload) = try await sendRequest(id: 0, data: initWriter.framedPacket(type: .initialize))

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
            let name = try reader.readString()
            let value = try reader.readString()
            if name == "posix-rename@openssh.com" && value == "1" {
                posixRename = true
            } else if name == "limits@openssh.com" && value == "1" {
                limitsSupported = true
            }
        }

        if limitsSupported { try await queryAndApplyOpenSSHLimits() }
        lock.withLock {
            supportsPosixRename = posixRename
            handshakeCompleted = true
        }
    }

    private func queryAndApplyOpenSSHLimits() async throws {
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeString("limits@openssh.com")
        let (type, payload) = try await sendRequest(id: reqID, data: writer.framedPacket(type: .extended))
        if type == SFTPPacketType.status.rawValue {
            let error = try decodeStatusError(payload)
            if case .remoteStatus(code: 8, _) = error { return } // SSH_FX_OP_UNSUPPORTED
            throw error
        }
        guard type == SFTPPacketType.extendedReply.rawValue else {
            throw SFTPError.protocolViolation("limits@openssh.com 返回意外包类型 (\(type))")
        }

        var reader = SFTPBufferReader(payload)
        _ = try reader.readUInt32() // id
        let limits = try SFTPServerLimits(
            maxPacketLength: reader.readUInt64(),
            maxReadLength: reader.readUInt64(),
            maxWriteLength: reader.readUInt64(),
            maxOpenHandles: reader.readUInt64()
        )
        applyNegotiatedLimits(limits)
    }

    private func applyNegotiatedLimits(_ limits: SFTPServerLimits) {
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
        }
        requests.useControlBlockSize(min(clampedRead, clampedWrite))
    }

    func pipelineDepth(blockSize: Int) -> Int {
        requests.windowBytes(blockSize: blockSize) / blockSize
    }

    /// Waits for the byte stream to end, preserving errors reported by the handle.
    public func waitForEnd() async throws {
        try await requests.waitForEnd()
    }

    public func close() {
        guard requests.finish(.success(())) else { return }
        Task { [handle] in await handle.close() }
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
