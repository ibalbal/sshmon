import Foundation

/// Owns a block-based `NotificationCenter` registration and removes it automatically on deallocation.
final class NotificationObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    init(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: AnyObject? = nil,
        using block: @escaping @Sendable (Notification) -> Void
    ) {
        self.center = center
        self.token = center.addObserver(forName: name, object: object, queue: nil, using: block)
    }

    deinit {
        center.removeObserver(token)
    }
}
