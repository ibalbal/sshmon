#if os(macOS)
import Foundation
import SSHMonCore

enum SSHBlockingExecutor {
    static func run<T: Sendable>(
        onCancel: @escaping @Sendable () -> Void,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        if Task.isCancelled {
            onCancel()
            throw SSHError.cancelled
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    onCancel()
                    continuation.resume(throwing: SSHError.cancelled)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try operation())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            onCancel()
        }
    }
}
#endif
