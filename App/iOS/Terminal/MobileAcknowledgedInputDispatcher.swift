import Foundation

/// FIFO input queue with transport acknowledgements for review notes. Ordinary input and
/// resizes retain coalescing; invalidation fails queued acknowledgements without waiting on IO.
final class MobileAcknowledgedInputDispatcher: @unchecked Sendable {
    private enum Operation {
        case write([UInt8], (@Sendable (Bool) -> Void)?)
        case resize(Int, Int)
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var invalidated = false
    private var scheduled = false
    private var pending: [Operation] = []
    private let writeHandler: @Sendable ([UInt8]) -> Bool
    private let resizeHandler: @Sendable (Int, Int) -> Void

    init(label: String, qos: DispatchQoS, writeHandler: @escaping @Sendable ([UInt8]) -> Bool,
         resizeHandler: @escaping @Sendable (Int, Int) -> Void) {
        queue = DispatchQueue(label: label, qos: qos)
        self.writeHandler = writeHandler
        self.resizeHandler = resizeHandler
    }

    @discardableResult
    func enqueueWrite(_ data: Data) -> Bool {
        guard !data.isEmpty else { return !lock.withLock { invalidated } }
        return enqueue(.write(Array(data), nil))
    }

    func writeAcknowledged(_ bytes: [UInt8]) async -> Bool {
        guard !bytes.isEmpty else { return false }
        return await withCheckedContinuation { continuation in
            let accepted = enqueue(.write(bytes, { continuation.resume(returning: $0) }))
            if !accepted { continuation.resume(returning: false) }
        }
    }

    @discardableResult
    func enqueueResize(cols: Int, rows: Int) -> Bool {
        guard cols > 0, rows > 0 else { return false }
        return enqueue(.resize(cols, rows))
    }

    func invalidate() {
        let callbacks: [@Sendable (Bool) -> Void] = lock.withLock {
            invalidated = true
            let callbacks = pending.compactMap { operation -> (@Sendable (Bool) -> Void)? in
                if case .write(_, let callback) = operation { return callback }
                return nil
            }
            pending.removeAll()
            return callbacks
        }
        callbacks.forEach { $0(false) }
    }

    private func enqueue(_ operation: Operation) -> Bool {
        let accepted = lock.withLock {
            guard !invalidated else { return false }
            switch operation {
            case .write(let bytes, nil):
                if let last = pending.indices.last, case .write(var previous, nil) = pending[last],
                   previous.count + bytes.count <= 65_536 {
                    pending[last] = .write([], nil)
                    previous.append(contentsOf: bytes)
                    pending[last] = .write(previous, nil)
                } else {
                    pending.append(operation)
                }
            case .resize:
                pending.removeAll { if case .resize = $0 { return true }; return false }
                pending.append(operation)
            case .write:
                pending.append(operation)
            }
            if !scheduled {
                scheduled = true
                queue.async { [self] in drain() }
            }
            return true
        }
        return accepted
    }

    private func drain() {
        while true {
            let operation: Operation? = lock.withLock {
                guard !invalidated, !pending.isEmpty else { scheduled = false; return nil }
                return pending.removeFirst()
            }
            guard let operation else { return }
            switch operation {
            case .write(let bytes, let callback):
                let succeeded = writeHandler(bytes)
                callback?(succeeded && !lock.withLock { invalidated })
            case .resize(let cols, let rows):
                resizeHandler(cols, rows)
            }
        }
    }
}
