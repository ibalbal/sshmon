import SSHMonCore
import SSHMonShared
import SSHMonSSHMac
import XCTest
@testable import SSHMonApp

@MainActor
final class NetdAuthenticationBoundaryTests: XCTestCase {
    private func makeController(_ client: ControlledAuthIPCClient) -> MeshDaemonController {
        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            ipcClient: client,
            defaults: .init()
        )
        controller.serverURLInput = "https://first.example"
        addTeardownBlock { @MainActor in await controller.shutdown() }
        return controller
    }

    func testChangingServerInvalidatesChallengeEvenIfOriginalAddressIsRestored() async {
        let client = ControlledAuthIPCClient()
        client.setLoginResult(.failure(MeshIPCError.totpRequired(statusCode: 401, message: "challenge")))
        let controller = makeController(client)
        await controller.authenticate(isRegister: false, username: "alice", password: "fixture", deviceName: "Mac")
        XCTAssertTrue(controller.isTOTPModalPresented)
        XCTAssertEqual(client.loginCalls, 1)

        controller.serverURLInput = "https://second.example"
        XCTAssertFalse(controller.isTOTPModalPresented)
        XCTAssertNil(controller.pendingTOTPContext)
        await controller.submitTOTPChallenge(code: "123456")
        controller.serverURLInput = "https://first.example"
        await controller.submitTOTPChallenge(code: "123456")

        XCTAssertEqual(client.loginCalls, 1)
        XCTAssertFalse(controller.isBusy)
    }

    func testColdReadinessRestoringDifferentAccountDoesNotSubmitStalePassword() async {
        let client = ControlledAuthIPCClient()
        let controller = makeController(client)
        client.setStatusResult(.success(MeshDaemonStatus(
            running: true, loggedIn: true, serverUrl: controller.serverURLInput,
            user: MeshUserInfo(id: "restored", username: "bob")
        )))
        await controller.authenticate(isRegister: false, username: "alice", password: "fixture", deviceName: "Mac")
        XCTAssertEqual(client.loginCalls, 0)
        XCTAssertEqual(controller.status.user?.id, "restored")
        XCTAssertFalse(controller.isBusy)
    }

    func testCancelledSendOwnsVerificationAndCannotReplayWhenStatusIsUnknown() async throws {
        let gate = NetdStatusRequestGate(maxExpectedRequests: 2)
        let client = ControlledAuthIPCClient(statusOverride: gate.nextStatus)
        client.setLoginResult(.failure(CancellationError()))
        let controller = makeController(client)
        let submission = Task {
            await controller.authenticate(isRegister: false, username: "alice", password: "fixture", deviceName: "Mac")
        }
        let before = try await gate.nextRequest("initial readiness")
        before.respond(.success(MeshDaemonStatus(running: true)))
        let verification = try await gate.nextRequest("verify the uncertain login")
        XCTAssertTrue(controller.isAuthenticationSubmitting)
        submission.cancel()
        controller.cancelPendingAuthentication()
        XCTAssertTrue(controller.isBusy)
        await controller.authenticate(isRegister: false, username: "alice", password: "fixture", deviceName: "Mac")
        XCTAssertEqual(client.loginCalls, 1)
        verification.respond(.failure(MeshIPCError.timedOut))
        await submission.value
        XCTAssertFalse(controller.isAuthenticationSubmitting)
        XCTAssertFalse(controller.isBusy)
        XCTAssertFalse(controller.operationBannerMessage.isEmpty)
        XCTAssertEqual(client.loginCalls, 1)
    }
}
