import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshAuthIPCTests: XCTestCase {

    func testMeshAPIErrorResponseBackwardCompatibilityAndTOTPRequired() throws {
        // Source-compatible init defaults totpRequired to false
        let legacyInit = MeshAPIErrorResponse(error: "invalid username or password")
        XCTAssertEqual(legacyInit.error, "invalid username or password")
        XCTAssertFalse(legacyInit.totpRequired)

        // Decoding payload without totpRequired defaults to false
        let plainJSON = Data(#"{"error":"invalid username or password"}"#.utf8)
        let decodedPlain = try JSONDecoder().decode(MeshAPIErrorResponse.self, from: plainJSON)
        XCTAssertEqual(decodedPlain, MeshAPIErrorResponse(error: "invalid username or password", totpRequired: false))

        // Decoding payload with totpRequired=true preserves flag and round-trips cleanly
        let totpJSON = Data(#"{"error":"该账号已开启两步验证（2FA）","totpRequired":true}"#.utf8)
        let decodedTOTP = try JSONDecoder().decode(MeshAPIErrorResponse.self, from: totpJSON)
        XCTAssertEqual(decodedTOTP.error, "该账号已开启两步验证（2FA）")
        XCTAssertTrue(decodedTOTP.totpRequired)

        let reencoded = try JSONEncoder().encode(decodedTOTP)
        let roundTripped = try JSONDecoder().decode(MeshAPIErrorResponse.self, from: reencoded)
        XCTAssertEqual(roundTripped, decodedTOTP)
    }

    func testMeshIPCClientDistinguishesTOTPRequiredFromAPIError() async throws {
        final class LoginRequestRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var requests: [MeshDaemonAuthRequest] = []

            func append(_ req: MeshDaemonAuthRequest) {
                lock.lock()
                requests.append(req)
                lock.unlock()
            }
        }

        let recorder = LoginRequestRecorder()
        let mockServer = MockUnixSocketPairServer { method, path, body in
            guard method == "POST", path == "/v1/auth/login" else {
                return .json(statusCode: 404, body: Data(#"{"error":"not found"}"#.utf8))
            }
            let req = try! JSONDecoder().decode(MeshDaemonAuthRequest.self, from: body)
            recorder.append(req)

            if req.username == "locked" {
                return .json(statusCode: 429, body: Data(#"{"error":"登录尝试过于频繁，请稍后再试"}"#.utf8))
            }
            if req.password != "Secret#2026" {
                return .json(statusCode: 401, body: Data(#"{"error":"invalid username or password"}"#.utf8))
            }
            guard let code = req.totpCode, !code.isEmpty else {
                return .json(
                    statusCode: 401,
                    body: Data(#"{"error":"该账号已开启两步验证（2FA），请输入 6 位动态验证码或恢复码","totpRequired":true}"#.utf8)
                )
            }
            guard code == "123456" else {
                return .json(
                    statusCode: 401,
                    body: Data(#"{"error":"两步验证码或恢复码无效","totpRequired":true}"#.utf8)
                )
            }
            let status = MeshDaemonStatus(
                running: true,
                loggedIn: true,
                serverUrl: req.serverUrl,
                selfNodeId: "node-mac-1",
                user: MeshUserInfo(id: "u-1", username: req.username, role: "admin", totpEnabled: true)
            )
            return .json(statusCode: 200, body: try! MeshJSON.makeEncoder().encode(status))
        }

        let client = MeshIPCClient(connectionProvider: { _ in try mockServer.connectClientFD() })

        // 1. Plain 401 error keeps exact .apiError(statusCode:message:) signature and isTOTPRequired == false
        do {
            _ = try await client.login(
                serverURL: "https://api.sshmon.com",
                username: "alice",
                password: "WrongPassword",
                deviceName: "Mac"
            )
            XCTFail("Expected MeshIPCError.apiError")
        } catch let error as MeshIPCError {
            XCTAssertFalse(error.isTOTPRequired)
            XCTAssertEqual(error, .apiError(statusCode: 401, message: "invalid username or password"))
            XCTAssertEqual(error.localizedDescription, "invalid username or password")
        }

        // 2. HTTP 429 rate-limit error maps to .apiError(statusCode: 429, ...)
        do {
            _ = try await client.login(
                serverURL: "https://api.sshmon.com",
                username: "locked",
                password: "Secret#2026",
                deviceName: "Mac"
            )
            XCTFail("Expected MeshIPCError.apiError(429)")
        } catch let MeshIPCError.apiError(statusCode, message) {
            XCTAssertEqual(statusCode, 429)
            XCTAssertEqual(message, "登录尝试过于频繁，请稍后再试")
        }

        // 3. Step 1 login without TOTP throws .totpRequired(statusCode: 401, message: ...)
        do {
            _ = try await client.login(
                serverURL: "https://api.sshmon.com",
                username: "alice",
                password: "Secret#2026",
                deviceName: "Mac"
            )
            XCTFail("Expected MeshIPCError.totpRequired")
        } catch let error as MeshIPCError {
            XCTAssertTrue(error.isTOTPRequired)
            XCTAssertEqual(
                error,
                .totpRequired(statusCode: 401, message: "该账号已开启两步验证（2FA），请输入 6 位动态验证码或恢复码")
            )
            XCTAssertEqual(error.localizedDescription, "该账号已开启两步验证（2FA），请输入 6 位动态验证码或恢复码")
        }

        // 4. Step 2 login with wrong TOTP throws .totpRequired(statusCode: 401, message: ...)
        do {
            _ = try await client.loginWithTOTP(
                serverURL: "https://api.sshmon.com",
                username: "alice",
                password: "Secret#2026",
                totpCode: "000000",
                deviceName: "Mac"
            )
            XCTFail("Expected MeshIPCError.totpRequired on bad code")
        } catch let MeshIPCError.totpRequired(statusCode, message) {
            XCTAssertEqual(statusCode, 401)
            XCTAssertEqual(message, "两步验证码或恢复码无效")
        }

        // 5. Step 2 login with valid TOTP trims whitespace and succeeds
        let loggedIn = try await client.loginWithTOTP(
            serverURL: "https://api.sshmon.com",
            username: "alice",
            password: "Secret#2026",
            totpCode: " 123456 \n",
            deviceName: "Mac"
        )
        XCTAssertTrue(loggedIn.loggedIn)
        XCTAssertEqual(loggedIn.user?.username, "alice")
        XCTAssertEqual(recorder.requests.last?.totpCode, "123456")
    }
}
