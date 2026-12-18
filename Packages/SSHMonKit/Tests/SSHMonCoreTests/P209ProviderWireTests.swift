import Foundation
import XCTest
@testable import SSHMonCore

final class P209ProviderWireTests: XCTestCase {
    private func golden(_ name: String) throws -> Data {
        try ConnectionContractHarness.loadContractFixture(named: "p2-09/\(name).json")
    }

    private func check(_ value: some Encodable, against fixture: Data) throws {
        XCTAssertEqual(try ContractJSONValue.parse(JSONEncoder().encode(value)), try ContractJSONValue.parse(fixture))
    }

    func testDirectedEventsMatchGo() throws {
        let data = try golden("events.prompt.credential")
        let prompt = try JSONDecoder().decode(AirTTYCredentialPrompt.self, from: data)
        XCTAssertEqual(prompt.need, [.password])
        XCTAssertEqual(prompt.endpoint.recordID, prompt.serverID)
        try check(prompt, against: data)

        let resultData = try golden("events.authResult")
        let result = try JSONDecoder().decode(AirTTYAuthResult.self, from: resultData)
        XCTAssertEqual(result.flightID, prompt.flightID)
        XCTAssertEqual(result.attemptID, prompt.attemptID)
        let endpoint = try XCTUnwrap(result.endpoints.first)
        XCTAssertEqual(endpoint.index, prompt.endpoint.index)
        XCTAssertEqual(endpoint.promptID, prompt.promptID)
        XCTAssertTrue(endpoint.passwordAccepted)
        try check(result, against: resultData)
    }

    func testAvailableSendsOnlyRequestedFields() throws {
        let sample = "fixture-only"
        let cases: [(String, AirTTYCredentialAnswer.Material)] = [
            ("", .password(sample)), (".privateKey", .privateKey(sample)),
            (".passphrase", .passphrase(sample)), (".certificatePEM", .certificatePEM(sample)),
            (".externalKeyCertificates", .externalKeyCertificates(["key-ref": sample]))
        ]
        for (suffix, material) in cases {
            let answer = AirTTYCredentialAnswer(promptID: "pr-1", result: .available([material]))
            try check(answer, against: golden("prompts.credential.available\(suffix).request"))
        }
    }

    func testNegativeAnswersNeverEmitMaterial() throws {
        let cases: [(String, AirTTYCredentialAnswer.Result)] = [
            ("missing", .missing), ("stale", .stale), ("cancelled", .cancelled), ("unavailable", .unavailable)
        ]
        for (name, result) in cases {
            let answer = AirTTYCredentialAnswer(promptID: "pr-1", result: result)
            try check(answer, against: golden("prompts.credential.\(name).request"))
        }
    }

    func testEmptyOrDuplicatedMaterialsCannotBeSentAsAvailable() {
        let cases: [[AirTTYCredentialAnswer.Material]] = [[], [.password("one"), .password("two")]]
        for materials in cases {
            let answer = AirTTYCredentialAnswer(promptID: "pr-1", result: .available(materials))
            XCTAssertThrowsError(try JSONEncoder().encode(answer))
        }
    }
}
