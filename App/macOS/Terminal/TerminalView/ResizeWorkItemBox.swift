import Foundation

final class ResizeWorkItemBox: @unchecked Sendable {
    var pendingWinSize: DispatchWorkItem?
    var hudAutoHide: DispatchWorkItem?

    func cancelAll() {
        pendingWinSize?.cancel()
        pendingWinSize = nil
        hudAutoHide?.cancel()
        hudAutoHide = nil
    }
}
