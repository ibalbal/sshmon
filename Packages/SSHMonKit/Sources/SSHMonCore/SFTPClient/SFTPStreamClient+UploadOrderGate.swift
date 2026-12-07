import Foundation

extension SFTPStreamClient {
    func sendOrderedWriteChunk(
        handle: Data,
        offset: UInt64,
        data: Data,
        ticket: Int,
        gate: SFTPUploadWriteOrderGate
    ) async throws {
        try Task.checkCancellation()
        let reqID = allocateRequestID()
        var writer = SFTPBufferWriter()
        writer.writeUInt32(reqID)
        writer.writeData(handle)
        writer.writeUInt64(offset)
        writer.writeData(data)
        let framed = writer.framedPacket(type: .write)
        let t0 = DispatchTime.now().uptimeNanoseconds

        let (type, payload): (UInt8, Data) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if closed {
                    lock.unlock()
                    continuation.resume(throwing: SFTPError.disconnected)
                    return
                }
                pendingRequests[reqID] = continuation
                lock.unlock()
                gate.enqueue(ticket: ticket, requestID: reqID, packet: framed)
            }
        } onCancel: { [weak self] in
            gate.abort()
            self?.failPendingRequest(id: reqID, with: SFTPError.cancelled)
        }
        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000_000.0
        try verifyOKStatus(type: type, payload: payload)
        recordTransferSample(bytes: data.count, durationSeconds: elapsedSec)
    }

    func failPendingRequest(id: UInt32, with error: Error) {
        lock.lock()
        let waiter = pendingRequests.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(throwing: error)
    }
}

/// Dispatches pipelined `SSH_FXP_WRITE` packets onto the transport FD in strict monotonic offset order
/// without blocking Swift concurrency threads, preventing sparse holes if a sequential server drops mid-flight.
final class SFTPUploadWriteOrderGate: @unchecked Sendable {
    private struct QueuedPacket {
        let requestID: UInt32
        let packet: Data
    }

    private let lock = NSLock()
    private let serialQueue = DispatchQueue(label: "com.airtty.sftp.upload-writer", qos: .userInitiated)
    private weak var client: SFTPStreamClient?
    private var nextTicket: Int = 0
    private var aborted = false
    private var buffered: [Int: QueuedPacket] = [:]

    init(client: SFTPStreamClient) {
        self.client = client
    }

    func enqueue(ticket: Int, requestID: UInt32, packet: Data) {
        var ready: [QueuedPacket] = []
        var wasAborted = false
        lock.lock()
        if aborted {
            wasAborted = true
        } else {
            buffered[ticket] = QueuedPacket(requestID: requestID, packet: packet)
            while let next = buffered.removeValue(forKey: nextTicket) {
                ready.append(next)
                nextTicket += 1
            }
        }
        lock.unlock()

        if wasAborted {
            client?.failPendingRequest(id: requestID, with: SFTPError.cancelled)
            return
        }
        guard !ready.isEmpty else { return }
        let batch = ready
        serialQueue.async { [weak self] in
            guard let self, let client = self.client else { return }
            for item in batch {
                if self.lock.withLock({ self.aborted }) {
                    client.failPendingRequest(id: item.requestID, with: SFTPError.cancelled)
                    continue
                }
                do {
                    try client.writeRaw(item.packet)
                } catch {
                    self.abort()
                    client.failPendingRequest(id: item.requestID, with: error)
                }
            }
        }
    }

    func abort() {
        let dropped: [QueuedPacket] = lock.withLock {
            aborted = true
            let vals = Array(buffered.values)
            buffered.removeAll()
            return vals
        }
        guard let client else { return }
        for item in dropped {
            client.failPendingRequest(id: item.requestID, with: SFTPError.cancelled)
        }
    }
}
