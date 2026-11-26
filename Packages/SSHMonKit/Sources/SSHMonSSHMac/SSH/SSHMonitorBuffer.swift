#if os(macOS)
import Foundation

final class SSHMonitorBuffer: @unchecked Sendable {
    static let maximumBytes = 65_536
    private let lock = NSLock()
    private var data = Data()

    func reset() {
        lock.lock()
        data.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func append(_ value: Data) {
        guard !value.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if value.count >= Self.maximumBytes {
            data = Data(value.suffix(Self.maximumBytes))
            return
        }
        let overflow = (data.count + value.count) - Self.maximumBytes
        if overflow > 0 {
            data.removeFirst(overflow)
        }
        data.append(value)
    }

    var string: String {
        lock.lock()
        let copy = data
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }
}
#endif
