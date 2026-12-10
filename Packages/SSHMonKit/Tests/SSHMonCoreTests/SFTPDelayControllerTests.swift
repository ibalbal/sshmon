import Foundation
import XCTest
@testable import SSHMonCore

final class SFTPDelayControllerTests: XCTestCase {
    private let block = 64 * 1_024

    func testSlowStartDoublesWindowEachRoundTripUntilTwoMiB() {
        let block = 32 * 1_024
        let clock = SFTPTestClock()
        var controller = AirTTYSFTPDelayController(now: { clock.now })
        XCTAssertEqual(controller.windowBytes(blockSize: block), block)
        var responses = 0
        for round in 1...6 {
            let inFlight = controller.windowBytes(blockSize: block) / block
            let sentAt = clock.now
            clock.advance(milliseconds: 15)
            for _ in 0..<inFlight {
                controller.recordResponse(sentAt: sentAt, acknowledgedBytes: block, blockSize: block)
                responses += 1
            }
            XCTAssertEqual(controller.windowBytes(blockSize: block), block << round)
        }
        XCTAssertEqual(controller.windowBytes(blockSize: block), 2 * 1_024 * 1_024)
        XCTAssertEqual(responses, 63)

        let sentAt = clock.now
        clock.advance(milliseconds: 15)
        controller.recordResponse(sentAt: sentAt, acknowledgedBytes: block, blockSize: block)
        XCTAssertEqual(controller.windowBytes(blockSize: block), 2 * 1_024 * 1_024)
        XCTAssertEqual(controller.baseDelayNanoseconds, 15_000_000)
        XCTAssertEqual(controller.queueDelayNanoseconds, 0)
    }

    func testHalfTargetEndsSlowStartForTheLifetimeOfTheChannel() {
        let clock = SFTPTestClock()
        var controller = AirTTYSFTPDelayController(now: { clock.now })

        func respond(after milliseconds: UInt64) {
            let sentAt = clock.now
            clock.advance(milliseconds: milliseconds)
            controller.recordResponse(sentAt: sentAt, acknowledgedBytes: block, blockSize: block)
        }

        respond(after: 10)
        respond(after: 34)
        XCTAssertEqual(controller.windowBytes(blockSize: block), 3 * block)

        respond(after: 35)
        XCTAssertEqual(controller.queueDelayNanoseconds, 25_000_000)
        let atThreshold = Double(3 * block) + Double(block) / 6
        XCTAssertEqual(controller.windowBytes(blockSize: block), Int(atThreshold))

        respond(after: 10)
        let belowThreshold = atThreshold + Double(block * block) / atThreshold
        XCTAssertEqual(controller.windowBytes(blockSize: block), Int(belowThreshold))

        respond(after: 1_000)
        XCTAssertEqual(controller.windowBytes(blockSize: block), block)
        clock.advance(milliseconds: 121_000)
        respond(after: 10)
        respond(after: 10)
        XCTAssertEqual(controller.queueDelayNanoseconds, 0)
        XCTAssertEqual(controller.windowBytes(blockSize: block), 2 * block + block / 2)
    }

    func testWindowShrinksAboveTargetAndStopsAtOneBlock() {
        let clock = SFTPTestClock()
        var controller = AirTTYSFTPDelayController(now: { clock.now })
        let firstRequest = clock.now
        clock.advance(milliseconds: 10)
        controller.recordResponse(sentAt: firstRequest, acknowledgedBytes: block, blockSize: block)
        let grown = controller.windowBytes(blockSize: block)
        XCTAssertEqual(grown, 2 * block)

        let secondRequest = clock.now
        clock.advance(milliseconds: 110)
        controller.recordResponse(sentAt: secondRequest, acknowledgedBytes: block, blockSize: block)
        XCTAssertEqual(controller.queueDelayNanoseconds, 100_000_000)
        XCTAssertEqual(controller.windowBytes(blockSize: block), grown - block / 2)

        let thirdRequest = clock.now
        clock.advance(milliseconds: 210)
        controller.recordResponse(sentAt: thirdRequest, acknowledgedBytes: block, blockSize: block)
        XCTAssertEqual(controller.windowBytes(blockSize: block), block)
    }

    func testBaselineRelearnsWhenSamplesAgeOutAcrossMinuteBoundaries() {
        let clock = SFTPTestClock()
        var controller = AirTTYSFTPDelayController(now: { clock.now })

        clock.advance(milliseconds: 59_980)
        let first = clock.now
        clock.advance(milliseconds: 10)
        controller.recordResponse(sentAt: first, acknowledgedBytes: block, blockSize: block)

        let second = clock.now
        clock.advance(milliseconds: 20)
        controller.recordResponse(sentAt: second, acknowledgedBytes: block, blockSize: block)
        XCTAssertEqual(controller.baseDelayNanoseconds, 10_000_000)

        clock.advance(milliseconds: 119_950)
        let third = clock.now
        clock.advance(milliseconds: 30)
        controller.recordResponse(sentAt: third, acknowledgedBytes: block, blockSize: block)
        XCTAssertEqual(controller.baseDelayNanoseconds, 10_000_000, "A sample exactly two minutes old is still in the window")

        let fourth = clock.now
        clock.advance(milliseconds: 40)
        controller.recordResponse(sentAt: fourth, acknowledgedBytes: block, blockSize: block)
        XCTAssertEqual(controller.baseDelayNanoseconds, 30_000_000)
        XCTAssertEqual(controller.queueDelayNanoseconds, 10_000_000)
    }

    func testBulkSFTPYieldsNearFiftyMillisecondsForInteractiveRequestsOnSameChannel() async throws {
        let clock = SFTPTestClock()
        let channel = SFTPDelayFixture(clock: clock, blockSize: block)
        let client = SFTPStreamClient(handle: channel, delay: AirTTYSFTPDelayController(now: { clock.now }))
        defer { client.close() }
        try await client.performHandshake()
        let baselinePath = try await client.realPath(".")
        XCTAssertEqual(baselinePath, "/fixture")

        let payload = Data(repeating: 0xA5, count: block)
        let fileHandle = Data("bulk-file".utf8)
        var pending: [AirTTYSFTPRequestQueue.Request] = []
        var offset: UInt64 = 0
        var queueDelays: [UInt64] = []
        var acknowledged = 0
        for _ in 0..<64 {
            while pending.count < 40 {
                pending.append(try client.enqueueWriteChunk(handle: fileHandle, offset: offset, data: payload))
                offset += UInt64(block)
            }

            let path = try await client.realPath(".")
            XCTAssertEqual(path, "/fixture")
            let probe = await channel.lastProbe
            let sample = try XCTUnwrap(probe)
            XCTAssertGreaterThan(sample.completedWrites, 0)
            XCTAssertLessThan(sample.completedWrites, pending.count, "The probe must run while bulk requests are queued")
            queueDelays.append(sample.rtt - SFTPDelayFixture.baseline)
            for request in pending.prefix(sample.completedWrites) {
                try await client.awaitWriteAcknowledgement(request)
            }
            pending.removeFirst(sample.completedWrites)
            acknowledged += sample.completedWrites
        }

        XCTAssertGreaterThan(acknowledged * block, 20 * 1_024 * 1_024)
        XCTAssertLessThan(queueDelays[0], AirTTYSFTPDelayController.targetNanoseconds)
        for delay in queueDelays.suffix(12) {
            XCTAssertEqual(Double(delay), Double(AirTTYSFTPDelayController.targetNanoseconds), accuracy: 5_000_000)
        }
    }
}

private final class SFTPTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 0

    var now: UInt64 { lock.withLock { time } }

    func advance(milliseconds: UInt64) {
        lock.withLock { time += milliseconds * 1_000_000 }
    }
}

/// Each probe goes through the same writer and request queue as the bulk data.
/// The simulated bottleneck adds 5 ms for every full bulk block waiting ahead.
private actor SFTPDelayFixture: SFTPHandle {
    struct Probe {
        let rtt: UInt64
        let completedWrites: Int
    }

    static let baseline: UInt64 = 10_000_000
    nonisolated let sessionID = "sftp-delay-fixture"
    nonisolated let route = AirTTYRoute(kind: .local, observedAt: .distantPast)
    private let clock: SFTPTestClock
    private let blockSize: Int
    private var pendingWrites: [(id: UInt32, bytes: Int)] = []
    private var reply = Data()
    private var waitingRead: CheckedContinuation<Void, Never>?
    private var closed = false
    private(set) var lastProbe: Probe?

    init(clock: SFTPTestClock, blockSize: Int) {
        self.clock = clock
        self.blockSize = blockSize
    }

    func read(maxBytes: Int) async throws -> Data {
        while !closed && reply.isEmpty {
            await withCheckedContinuation { waitingRead = $0 }
        }
        let chunk = Data(reply.prefix(maxBytes))
        reply.removeFirst(chunk.count)
        return chunk
    }

    func close() {
        closed = true
        waitingRead?.resume()
        waitingRead = nil
    }

    func write(_ packet: Data) throws {
        var request = SFTPBufferReader(packet)
        _ = try request.readUInt32()
        switch try request.readUInt8() {
        case SFTPPacketType.initialize.rawValue:
            var version = SFTPBufferWriter()
            version.writeUInt32(3)
            clock.advance(milliseconds: Self.baseline / 1_000_000)
            respond(with: version.framedPacket(type: .version))
        case SFTPPacketType.write.rawValue:
            let id = try request.readUInt32()
            _ = try request.readData()
            _ = try request.readUInt64()
            pendingWrites.append((id, try request.readData().count))
        case SFTPPacketType.realpath.rawValue:
            let id = try request.readUInt32()
            let sentAt = clock.now
            let queuedBlocks = pendingWrites.reduce(0) { $0 + $1.bytes } / blockSize
            clock.advance(milliseconds: Self.baseline / 1_000_000 + UInt64(max(0, queuedBlocks - 1)) * 5)
            lastProbe = Probe(rtt: clock.now - sentAt, completedWrites: pendingWrites.count)

            var responses = Data()
            for write in pendingWrites {
                var status = SFTPBufferWriter()
                status.writeUInt32(write.id)
                status.writeUInt32(SFTPError.statusOK)
                status.writeString("")
                status.writeString("")
                responses.append(status.framedPacket(type: .status))
            }
            pendingWrites.removeAll()
            var path = SFTPBufferWriter()
            path.writeUInt32(id)
            path.writeUInt32(1)
            path.writeString("/fixture")
            path.writeString("")
            path.writeAttributes(SFTPFileAttributes())
            responses.append(path.framedPacket(type: .name))
            respond(with: responses)
        default:
            throw SFTPError.protocolViolation("Unexpected simulated SFTP request")
        }
    }

    private func respond(with bytes: Data) {
        reply.append(bytes)
        waitingRead?.resume()
        waitingRead = nil
    }
}
