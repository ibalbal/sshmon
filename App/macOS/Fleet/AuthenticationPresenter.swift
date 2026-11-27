import AppKit
import SwiftUI
import SSHMonCore

@MainActor
final class AuthenticationPresenter: NSObject, NSWindowDelegate {
    private struct Pending {
        let request: SSHAuthenticationRequest
        let continuation: CheckedContinuation<SSHAuthenticationResponse, Never>
    }
    private var queue = AuthenticationQueuePolicy()
    private var pending: [UUID: Pending] = [:]
    private var window: NSWindow?

    func respond(to request: SSHAuthenticationRequest, hostID: UUID) async -> SSHAuthenticationResponse {
        await withTaskCancellationHandler {
            if Task.isCancelled { return .cancel }
            return await withCheckedContinuation { continuation in
                guard queue.enqueue(id: request.id, hostID: hostID) else { continuation.resume(returning: .cancel); return }
                pending[request.id] = Pending(request: request, continuation: continuation)
                showNext()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id: request.id, response: .cancel) }
        }
    }

    func cancel(hostID: UUID) {
        let oldActive = queue.active?.id
        let ids = queue.cancel(hostID: hostID)
        for id in ids { pending.removeValue(forKey: id)?.continuation.resume(returning: .cancel) }
        if let oldActive, ids.contains(oldActive) { hideWindow(); showNext() }
    }
    func cancelAll() {
        let values = Array(pending.values)
        pending.removeAll(); queue = AuthenticationQueuePolicy()
        hideWindow()
        for value in values { value.continuation.resume(returning: .cancel) }
    }
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window, let id = queue.active?.id else { return }
        finish(id: id, response: .cancel)
    }
    func refreshWindowTitle() {
        guard let window, let id = queue.active?.id, let value = pending[id] else { return }
        window.title = resolvedWindowTitle(for: value.request)
    }
    private func finish(id: UUID, response: SSHAuthenticationResponse) {
        let wasActive = queue.active?.id == id
        guard queue.remove(id: id) != nil, let value = pending.removeValue(forKey: id) else { return }
        if wasActive { hideWindow() }
        value.continuation.resume(returning: response)
        if wasActive { showNext() }
    }
    private func hideWindow() {
        let old = window; window = nil
        old?.delegate = nil
        old?.contentViewController = nil
        old?.contentView = nil
        old?.close()
    }
    private func resolvedWindowTitle(for request: SSHAuthenticationRequest) -> String {
        let lang = AppLanguageStore.shared
        switch request.kind {
        case .hostTrust:
            return request.isHostKeyChanged
                ? lang.tr("警告：服务器主机密钥已变更")
                : lang.tr("核对服务器身份")
        case .oneTimeCode:
            if let title = request.promptTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return title
            }
            return lang.tr("双重验证（2FA / 验证码）")
        default:
            return lang.tr("SSH 安全认证")
        }
    }
    private func showNext() {
        guard window == nil, let id = queue.active?.id, let value = pending[id] else { return }
        let request = value.request
        let view = AuthenticationView(request: request) { [weak self] response in self?.finish(id: id, response: response) }
            .withAppLanguageEnvironment()
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.title = resolvedWindowTitle(for: request)
        window.styleMask = [.titled, .closable]; window.delegate = self
        window.appearance = AppAppearanceStore.shared.value.nativeAppearance
        window.level = .modalPanel; window.isReleasedWhenClosed = false
        window.center(); self.window = window
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
}
