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

/// Tracks active upload write tasks so parent task cancellation immediately aborts every
/// in-flight `SSH_FXP_WRITE` request without waiting for a stalled server response.
final class SFTPUploadTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var tasks: [Int: Task<Void, Error>] = [:]

    func register(_ task: Task<Void, Error>, id: Int) {
        let shouldCancelNow: Bool = lock.withLock {
            if cancelled { return true }
            tasks[id] = task
            return false
        }
        if shouldCancelNow {
            task.cancel()
        }
    }

    func unregister(id: Int) {
        lock.withLock { _ = tasks.removeValue(forKey: id) }
    }

    func cancelAll() {
        let active: [Task<Void, Error>] = lock.withLock {
            cancelled = true
            let list = Array(tasks.values)
            tasks.removeAll()
            return list
        }
        for task in active {
            task.cancel()
        }
    }
}

/// Dispatches pipelined `SSH_FXP_WRITE` packets onto the transport FD in strict monotonic offset order
/// using a lock-guarded FIFO drain queue so OS thread preemption can never reorder consecutive tickets.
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
    private var abortError: Error = SFTPError.cancelled
    private var isDraining = false
    private var buffered: [Int: QueuedPacket] = [:]
    private var pendingDispatch: [QueuedPacket] = []
    private var dispatchHead: Int = 0

    init(client: SFTPStreamClient) {
        self.client = client
    }

    func enqueue(ticket: Int, requestID: UInt32, packet: Data) {
        var immediateFailure: Error?
        var shouldScheduleDrain = false

        lock.lock()
        if aborted {
            immediateFailure = abortError
        } else {
            buffered[ticket] = QueuedPacket(requestID: requestID, packet: packet)
            while let next = buffered.removeValue(forKey: nextTicket) {
                pendingDispatch.append(next)
                nextTicket += 1
            }
            if !isDraining && dispatchHead < pendingDispatch.count {
                isDraining = true
                shouldScheduleDrain = true
            }
        }
        lock.unlock()

        if let immediateFailure {
            client?.failPendingRequest(id: requestID, with: immediateFailure)
            return
        }
        if shouldScheduleDrain {
            serialQueue.async {
                self.drainPending()
            }
        }
    }

    private func drainPending() {
        while true {
            let nextItem: QueuedPacket? = lock.withLock {
                guard !aborted, dispatchHead < pendingDispatch.count else {
                    isDraining = false
                    if dispatchHead >= pendingDispatch.count {
                        pendingDispatch.removeAll(keepingCapacity: false)
                        dispatchHead = 0
                    }
                    return nil
                }
                let item = pendingDispatch[dispatchHead]
                dispatchHead += 1
                if dispatchHead >= 64 && dispatchHead * 2 >= pendingDispatch.count {
                    pendingDispatch.removeFirst(dispatchHead)
                    dispatchHead = 0
                }
                return item
            }
            guard let item = nextItem else { return }
            guard let client = self.client else {
                abort(with: SFTPError.disconnected)
                return
            }
            do {
                try client.writeRaw(item.packet)
            } catch {
                abort(with: error)
                client.failPendingRequest(id: item.requestID, with: error)
                return
            }
        }
    }

    func abort(with error: Error = SFTPError.cancelled) {
        let (dropped, resolvedError): ([QueuedPacket], Error) = lock.withLock {
            if !aborted {
                aborted = true
                abortError = error
            }
            var items = Array(buffered.values)
            buffered.removeAll()
            if dispatchHead < pendingDispatch.count {
                items.append(contentsOf: pendingDispatch[dispatchHead...])
            }
            pendingDispatch.removeAll()
            dispatchHead = 0
            return (items, abortError)
        }
        guard let client else { return }
        for item in dropped {
            client.failPendingRequest(id: item.requestID, with: resolvedError)
        }
    }
}
