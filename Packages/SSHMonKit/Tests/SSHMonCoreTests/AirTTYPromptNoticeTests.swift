import XCTest
@testable import SSHMonCore

@MainActor
final class AirTTYPromptNoticeTests: XCTestCase {
    func testQuestionlessChallengeSurvivesUntilSameSessionAsksOrEnds() async {
        let store = ConnectionEventStore()
        let notice = AirTTYPrompt(
            promptID: "touch-device", sessionID: "shell", kind: .challenge,
            host: "example.test", port: 22, username: "ops", title: ""
        )
        XCTAssertFalse(notice.requiresAnswer)

        await store.apply(.prompt(notice))
        await store.apply(.state(.init(sessionID: "files", state: .connected)))
        var state = await store.current
        XCTAssertEqual(state.prompts[notice.id], notice)

        var challenge = notice
        challenge.promptID = "confirm-identity"
        challenge.questions = [.init(text: "Code", echo: false)]
        XCTAssertTrue(challenge.requiresAnswer)
        await store.apply(.prompt(challenge))
        state = await store.current
        XCTAssertNil(state.prompts[notice.id])
        XCTAssertEqual(state.prompts[challenge.id], challenge)

        // Only transient device notices are inferred to close from the connection state.
        await store.apply(.prompt(notice))
        await store.apply(.state(.init(sessionID: "shell", state: .failed)))
        state = await store.current
        XCTAssertNil(state.prompts[notice.id])
        XCTAssertEqual(state.prompts[challenge.id], challenge)
    }
}
