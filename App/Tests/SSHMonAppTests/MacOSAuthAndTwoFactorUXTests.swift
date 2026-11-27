import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MacOSAuthAndTwoFactorUXTests: XCTestCase {

    // MARK: - 1. Password Single-Line Configuration & Newline Stripping

    @MainActor
    func testPasteableSecureFieldSingleLineConfigAndNewlineStripping() throws {
        _ = NSApplication.shared

        XCTAssertEqual(PasteableSecureField.sanitize("PlainPass123"), "PlainPass123")
        XCTAssertEqual(PasteableSecureField.sanitize("TrailingLF\n"), "TrailingLF")
        XCTAssertEqual(PasteableSecureField.sanitize("TrailingCR\r"), "TrailingCR")
        XCTAssertEqual(PasteableSecureField.sanitize("TrailingCRLF\r\n"), "TrailingCRLF")
        XCTAssertEqual(PasteableSecureField.sanitize("A\r\nB\nC\rD"), "ABCD")

        final class Box { var text = "" }
        let box = Box()
        let binding = Binding<String>(get: { box.text }, set: { box.text = $0 })

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(rootView: SettingsPasswordInput(text: binding).padding(16))
        hosting.frame = window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 360, height: 120)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        let secureField = try XCTUnwrap(findSubview(ofType: PasteableSecureField.SecureEditor.self, in: hosting))
        XCTAssertFalse(secureField.isBezeled)
        XCTAssertTrue(secureField.usesSingleLineMode)
        XCTAssertEqual(secureField.cell?.wraps, false)
        XCTAssertEqual(secureField.cell?.isScrollable, true)
        XCTAssertEqual(secureField.lineBreakMode, .byClipping)
        XCTAssertEqual(secureField.contentType, .password)

        // Verify pastePassword strips \r and \n before syncing
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        let wrotePB = pb.setString("Argon2Secret!99\r\n", forType: .string)
        secureField.pasteboard = pb
        if !wrotePB || pb.string(forType: .string) == nil {
            secureField.pasteboardStringProvider = { "Argon2Secret!99\r\n" }
        }
        secureField.pastePassword(nil)
        XCTAssertEqual(secureField.stringValue, "Argon2Secret!99")
        XCTAssertEqual(box.text, "Argon2Secret!99")

        // Verify controlTextDidChange strips embedded newlines
        let coordinator = try XCTUnwrap(secureField.delegate as? PasteableSecureField.Coordinator)
        secureField.stringValue = "ChangedWithNewline\n"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: secureField))
        XCTAssertEqual(secureField.stringValue, "ChangedWithNewline")
        XCTAssertEqual(box.text, "ChangedWithNewline")

        // Verify controlTextDidEndEditing syncs owner.text and strips \r\n
        secureField.stringValue = "EndEditingSecret\r\n"
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: secureField))
        XCTAssertEqual(secureField.stringValue, "EndEditingSecret")
        XCTAssertEqual(box.text, "EndEditingSecret")
    }

    // MARK: - 2. InProcessMeshIPCClient Structured TOTP Challenge Decoding

    @MainActor
    func testInProcessMeshIPCClientThrowsMeshTOTPChallengeErrorOnTotpRequired() async throws {
        let backend = TwoFactorAuthMockBackend(expectedUser: "alice", expectedPassword: "validPassword123", validTOTP: "654321")
        let client = InProcessMeshIPCClient(backend: backend)

        // Wrong password -> regular MeshIPCError.apiError (totpRequired omitted/false)
        do {
            _ = try await client.loginWithTOTP(
                serverURL: "https://api.sshmon.com",
                username: "alice",
                password: "wrongPassword",
                totpCode: nil,
                deviceName: "MacBook Pro"
            )
            XCTFail("Expected wrong password to throw MeshIPCError.apiError")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 401)
            XCTAssertEqual(message, "invalid username or password")
        }

        // Valid password, empty TOTP -> structured MeshTOTPChallengeError
        do {
            _ = try await client.loginWithTOTP(
                serverURL: "https://api.sshmon.com",
                username: "alice",
                password: "validPassword123",
                totpCode: nil,
                deviceName: "MacBook Pro"
            )
            XCTFail("Expected Step 1 2FA account login to throw MeshTOTPChallengeError")
        } catch let challenge as MeshTOTPChallengeError {
            XCTAssertEqual(challenge.statusCode, 401)
            XCTAssertTrue(challenge.message.contains("两步验证"))
        }
    }

    // MARK: - 3. Step 1 Challenge -> Step 2 Wrong TOTP -> Step 2 Valid TOTP Completion

    @MainActor
    func testTwoStepTOTPModalStateSeparationErrorAndValidCompletion() async throws {
        let suiteName = "com.sshmon.tests.auth2fa.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-auth2fa-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backend = TwoFactorAuthMockBackend(expectedUser: "ops", expectedPassword: "CorrectHorseBattery!", validTOTP: "246810")
        let client = InProcessMeshIPCClient(backend: backend)
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("state", isDirectory: true),
            ipcClient: client,
            defaults: defaults
        )
        defer { controller.shutdown() }

        controller.setBanner("上一轮残留提示", isError: true)

        // Step 1: password with trailing CRLF is sanitized, succeeds Step 1, opens 2FA modal WITHOUT background error banner
        await controller.authenticate(
            isRegister: false,
            username: "ops",
            password: "CorrectHorseBattery!\r\n",
            totpCode: "",
            deviceName: "Mac Studio"
        )
        XCTAssertFalse(controller.status.loggedIn)
        XCTAssertTrue(controller.totpRequiredForLogin)
        XCTAssertTrue(controller.isTOTPModalPresented)
        XCTAssertEqual(controller.pendingTOTPUsername, "ops")
        XCTAssertEqual(controller.totpModalError, "")
        XCTAssertEqual(controller.bannerMessage, "", "Step 1 2FA challenge must not display an error banner on background form")
        XCTAssertFalse(controller.bannerIsError)

        // Step 2 (invalid code): keeps modal open and surfaces error inside totpModalError
        await controller.submitTOTPChallenge(code: "000000")
        XCTAssertFalse(controller.status.loggedIn)
        XCTAssertTrue(controller.isTOTPModalPresented)
        XCTAssertEqual(controller.totpModalError, "两步验证码或恢复码无效")
        XCTAssertEqual(controller.bannerMessage, "")

        // Step 2 (valid code): completes login, closes 2FA modal, clears modal error
        await controller.submitTOTPChallenge(code: "246810")
        XCTAssertTrue(controller.status.loggedIn)
        XCTAssertEqual(controller.status.user?.username, "ops")
        XCTAssertFalse(controller.isTOTPModalPresented)
        XCTAssertFalse(controller.totpRequiredForLogin)
        XCTAssertEqual(controller.totpModalError, "")
        XCTAssertFalse(controller.bannerIsError)

        // Verify cancelTOTPChallenge resets modal state cleanly after logout + re-challenge
        await controller.logout()
        XCTAssertFalse(controller.status.loggedIn)
        await controller.authenticate(isRegister: false, username: "ops", password: "CorrectHorseBattery!", totpCode: "", deviceName: "Mac Studio")
        XCTAssertTrue(controller.isTOTPModalPresented)
        controller.cancelTOTPChallenge()
        XCTAssertFalse(controller.isTOTPModalPresented)
        XCTAssertFalse(controller.totpRequiredForLogin)
        XCTAssertEqual(controller.totpModalError, "")
    }

    // MARK: - 4. SidebarAccountModalSheet 2FA Modal & 6-Digit Paste Auto-Submit

    @MainActor
    func testSidebarAccountModalSheetPresentsTwoFactorModalAndAutoSubmitsOnPaste() async throws {
        _ = NSApplication.shared
        let suiteName = "com.sshmon.tests.sidebarsheet2fa.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-sidebar2fa-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempDir,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            initialServers: []
        )
        let backend = TwoFactorAuthMockBackend(expectedUser: "secops", expectedPassword: "StrongPassword#1", validTOTP: "482910")
        let mesh = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: tempDir.appendingPathComponent("mesh-state", isDirectory: true),
            ipcClient: InProcessMeshIPCClient(backend: backend),
            defaults: defaults
        )
        defer {
            mesh.shutdown()
            Task { await model.shutdown() }
        }

        mesh.setBanner("陈旧报错应在打开弹窗时清除", isError: true)
        var didCloseSheet = false

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let hosting = NSHostingView(
            rootView: SidebarAccountModalSheet(
                model: model,
                mesh: mesh,
                onClose: { didCloseSheet = true }
            )
        )
        hosting.frame = window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 620, height: 560)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        // Step 1 from SidebarAccountModalSheet origin triggers 2FA modal presentation
        await mesh.authenticate(
            isRegister: false,
            username: "secops",
            password: "StrongPassword#1",
            totpCode: "",
            deviceName: "Mac mini",
            origin: .sidebarAccountSheet
        )
        XCTAssertTrue(mesh.isTOTPModalPresented)
        XCTAssertEqual(mesh.totpChallengeOrigin, .sidebarAccountSheet)
        hosting.layoutSubtreeIfNeeded()

        let otpField = try XCTUnwrap(
            findSubview(ofType: MeshOTPPinInput.OTPCaptureField.self, in: hosting),
            "SidebarAccountModalSheet must present MeshTwoFactorModalSheet with 6-digit MeshOTPPinInput when isTOTPModalPresented is true"
        )

        // Paste formatted 6-digit code with spaces/hyphen/newline -> filters to 6 digits and auto-submits!
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        let wrotePB = pb.setString(" 482-910 \r\n", forType: .string)
        otpField.pasteboard = pb
        if !wrotePB || pb.string(forType: .string) == nil {
            otpField.pasteboardStringProvider = { " 482-910 \r\n" }
        }
        otpField.pasteCode(nil)

        for _ in 0..<50 {
            if mesh.status.loggedIn { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertTrue(mesh.status.loggedIn)
        XCTAssertFalse(mesh.isTOTPModalPresented)
        XCTAssertTrue(didCloseSheet, "SidebarAccountModalSheet must auto-dismiss once 2FA verification completes login")
    }

    @MainActor
    private func findSubview<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = findSubview(ofType: type, in: child) {
                return found
            }
        }
        return nil
    }
}

private final class TwoFactorAuthMockBackend: SSHInProcessCoreBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let expectedUser: String
    private let expectedPassword: String
    private let validTOTP: String
    private var currentStatus: MeshDaemonStatus

    init(expectedUser: String, expectedPassword: String, validTOTP: String) {
        self.expectedUser = expectedUser
        self.expectedPassword = expectedPassword
        self.validTOTP = validTOTP
        self.currentStatus = MeshDaemonStatus(running: true, version: "0.7.9", loggedIn: false, serverUrl: "https://api.sshmon.com")
    }

    func initialize(stateDirectory: String) throws {}

    func meshCall(requestJSON: String) -> String {
        let outer = (try? JSONSerialization.jsonObject(with: Data(requestJSON.utf8)) as? [String: Any]) ?? [:]
        let method = outer["method"] as? String ?? "GET"
        let path = outer["path"] as? String ?? ""
        let bodyRaw = outer["body"] as? String ?? ""

        let (statusCode, responseBody): (Int, String) = lock.withLock {
            if method == "GET" && path == "/v1/status" {
                let encoded = (try? MeshJSON.makeEncoder().encode(currentStatus)) ?? Data("{}".utf8)
                return (200, String(decoding: encoded, as: UTF8.self))
            }
            if method == "POST" && path == "/v1/auth/logout" {
                currentStatus.loggedIn = false
                currentStatus.signalConnected = false
                currentStatus.user = nil
                let encoded = (try? MeshJSON.makeEncoder().encode(currentStatus)) ?? Data("{}".utf8)
                return (200, String(decoding: encoded, as: UTF8.self))
            }
            if method == "POST" && path == "/v1/auth/login" {
                guard let req = try? MeshJSON.makeDecoder().decode(MeshDaemonAuthRequest.self, from: Data(bodyRaw.utf8)) else {
                    return (400, #"{"error":"invalid request"}"#)
                }
                guard req.username == expectedUser && req.password == expectedPassword else {
                    return (401, #"{"error":"invalid username or password"}"#)
                }
                let code = (req.totpCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if code.isEmpty {
                    return (401, #"{"error":"该账号已开启两步验证（2FA），请输入 6 位动态验证码或恢复码","totpRequired":true}"#)
                }
                guard code == validTOTP || code == "ABCD-EFGH" else {
                    return (401, #"{"error":"两步验证码或恢复码无效","totpRequired":true}"#)
                }
                currentStatus.loggedIn = true
                currentStatus.signalConnected = true
                currentStatus.serverUrl = req.serverUrl
                currentStatus.selfNodeId = "node-2fa-verified"
                currentStatus.user = MeshUserInfo(id: "u-2fa", username: req.username)
                let encoded = (try? MeshJSON.makeEncoder().encode(currentStatus)) ?? Data("{}".utf8)
                return (200, String(decoding: encoded, as: UTF8.self))
            }
            return (404, #"{"error":"not found"}"#)
        }

        let envelope = InProcessMeshControlResponse(
            ok: (200..<300).contains(statusCode),
            statusCode: statusCode,
            body: responseBody,
            error: ""
        )
        let data = (try? MeshJSON.makeEncoder().encode(envelope)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    func respondPrompt(promptID: String, approved: Bool) -> Bool { true }
    func startCollector(requestJSON: String) -> Int64 { 0 }
    func pollCollector(handle: Int64, timeoutMs: Int32) -> String { #"{"state":"stopped"}"# }
    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { false }
    func stopCollector(handle: Int64) {}
    func execScript(requestJSON: String) -> String { #"{"ok":false,"error":"unused"}"# }
    func openTerminal(requestJSON: String) -> Int64 { 0 }
    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent { .timeout }
    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 { 0 }
    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 { 0 }
    func closeTerminal(handle: Int64) {}
    func openSFTPFD(requestJSON: String) throws -> Int32 { throw InProcessSSHError.bridgeError("unused") }
}
