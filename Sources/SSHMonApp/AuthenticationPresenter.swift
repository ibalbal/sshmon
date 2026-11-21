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
    private func showNext() {
        guard window == nil, let id = queue.active?.id, let value = pending[id] else { return }
        let request = value.request
        let view = AuthenticationView(request: request) { [weak self] response in self?.finish(id: id, response: response) }
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.title = request.kind == .hostTrust ? "核对服务器身份" : "SSH 安全认证"
        window.styleMask = [.titled, .closable]; window.delegate = self
        window.appearance = AppAppearanceStore.shared.value.nativeAppearance
        window.level = .modalPanel; window.isReleasedWhenClosed = false
        window.center(); self.window = window
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
}

private struct AuthenticationView: View {
    private static let rememberDefaultsKey = "auth.rememberInKeychain.v1"
    let request: SSHAuthenticationRequest
    let complete: (SSHAuthenticationResponse) -> Void
    @State private var secret = ""
    @State private var revealSecret = false
    @State private var remember: Bool

    init(request: SSHAuthenticationRequest, complete: @escaping (SSHAuthenticationResponse) -> Void) {
        self.request = request
        self.complete = complete
        let savedRemember = UserDefaults.standard.object(forKey: Self.rememberDefaultsKey) as? Bool ?? true
        _remember = State(initialValue: request.canRemember ? savedRemember : false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(request.kind == .hostTrust ? "确认首次连接的服务器" : "完成 SSH 认证", systemImage: request.kind == .hostTrust ? "checkmark.shield" : "lock.shield")
                .font(.title3.weight(.semibold))
            Text(request.target).fontWeight(.medium).textSelection(.enabled)
            Text(sanitized(request.prompt)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if request.kind == .hostTrust {
                if let fingerprint = request.fingerprint {
                    Text(fingerprint).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                Text("请通过可信渠道与服务器管理员核对指纹。已知主机密钥变化不会在此自动覆盖。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                let placeholder = request.kind == .privateKeyPassphrase ? "私钥口令" : "密码或认证响应"
                HStack(spacing: 8) {
                    if revealSecret {
                        TextField(placeholder, text: $secret)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                            .onSubmit { submit() }
                    } else {
                        PasteableSecureField(placeholder, text: $secret, onSubmit: submit, autofocus: true)
                            .frame(height: 24)
                    }
                    Button {
                        revealSecret.toggle()
                    } label: {
                        Image(systemName: revealSecret ? "eye.slash" : "eye")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(.borderless)
                    .help(revealSecret ? "隐藏密码内容" : "显示输入的密码以便核对")
                    .accessibilityLabel(revealSecret ? "隐藏密码" : "显示密码")
                }
                if request.canRemember {
                    Toggle("保存到 macOS 钥匙串（下次自动登录）", isOn: $remember)
                        .onChange(of: remember) { _, next in
                            UserDefaults.standard.set(next, forKey: Self.rememberDefaultsKey)
                        }
                }
                Text(request.canRemember ? "凭据加密存入系统钥匙串；取消勾选则仅本次生效。" : "此认证响应不会保存。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { secret = ""; complete(.cancel) }.keyboardShortcut(.cancelAction)
                Button(request.kind == .hostTrust ? "信任并继续" : "继续") { submit() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(request.kind == .hostTrust && request.fingerprint == nil)
            }
        }
        .padding(24).frame(width: 440)
    }

    private func submit() {
        if request.kind == .hostTrust { complete(request.fingerprint == nil ? .cancel : .approveHost) }
        else {
            let value = secret
            secret = ""
            complete(.provide(value, remember: request.canRemember && remember))
        }
    }

    private func sanitized(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }.prefix(3000))
    }
}
