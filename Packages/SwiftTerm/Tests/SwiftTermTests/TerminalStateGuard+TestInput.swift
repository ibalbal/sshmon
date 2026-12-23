@testable import SwiftTerm

extension TerminalStateGuard {
    func feed(text: String) {
        feed(buffer: Array(text.utf8)[...])
    }

    func feed(buffer: ArraySlice<UInt8>) {
        var remaining = buffer
        while !remaining.isEmpty {
            let consumed = feed(remaining)
            precondition(consumed > 0)
            remaining = remaining.dropFirst(consumed)
        }
    }

    func encode(_ key: TerminalKeyEvent) -> [UInt8] {
        withViewportLock { $0.encode(key) }
    }

    func encode(_ mouse: TerminalMouseEvent) -> [UInt8] {
        withViewportLock { $0.encode(mouse) }
    }

    func drainReplies() -> [[UInt8]] {
        drainEvents().compactMap {
            guard case .send(let data) = $0 else { return nil }
            return Array(data)
        }
    }
}
