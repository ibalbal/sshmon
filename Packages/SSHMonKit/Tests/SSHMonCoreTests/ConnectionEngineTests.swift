import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionEngineTests: XCTestCase {
    func testTargetEngineDefaultAndStrictDecoding() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let encoder = AirTTYConnectionJSON.makeEncoder()
        let source = try wireFixture("plan.request.json")
        let implicit = try decoder.decode(AirTTYConnectionTarget.self, from: source)
        XCTAssertEqual(implicit.engine, .auto)
        XCTAssertEqual(try ContractJSONValue.parse(encoder.encode(implicit)), try ContractJSONValue.parse(source))

        for (value, preference) in [("", AirTTYEnginePreference.auto), ("auto", .auto), ("sshcore", .sshcore), ("openssh", .openssh)] {
            let data = try fixtureJSON("plan.request.json", replacing: ["engine": value])
            let target = try decoder.decode(AirTTYConnectionTarget.self, from: data)
            XCTAssertEqual(target.engine, preference)
        }
        for value: Any in ["futureEngine", NSNull(), 1] {
            let data = try fixtureJSON("plan.request.json", replacing: ["engine": value])
            XCTAssertThrowsError(try decoder.decode(AirTTYConnectionTarget.self, from: data))
        }
    }

    func testUnknownEngineReasonFailsDecodingInEachWirePayload() throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let options = try fixtureJSON(
            "q48/engine-options.response.json",
            replacing: ["auto": ["engine": "openssh", "reasons": ["gssapi", "futureReason"]]]
        )
        let probe = try fixtureJSON("test.response.json", replacing: ["engineReasons": ["futureReason"]])
        let failure = try fixtureJSON(
            "q48/error.openssh-required.json", replacing: ["detail": ["gssapi", "futureReason"]]
        )
        XCTAssertThrowsError(try decoder.decode(AirTTYEngineOptions.self, from: options))
        XCTAssertThrowsError(try decoder.decode(AirTTYProbeReport.self, from: probe))
        XCTAssertThrowsError(try decoder.decode(AirTTYConnError.self, from: failure))
    }

    func testMaintenanceClientReplaysEngineOptionsAndStructuredErrors() async throws {
        let server = ConnectionSocketScript()
        let epoch = "engine-epoch"
        await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
        let route = "POST /v1/conn/engine-options"
        let request = try wireFixture("q48/engine-options.request.json")
        let options = try wireFixture("q48/engine-options.response.json")
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let target = try decoder.decode(AirTTYEngineOptionsRequest.self, from: request).target
        let client = ConnectionClient(transport: server)

        await server.enqueue(route, .response(body: options))
        let actual = try await client.maintenance.engineOptions(target: target)
        XCTAssertEqual(actual, try decoder.decode(AirTTYEngineOptions.self, from: options))
        XCTAssertEqual(actual.auto.engine, .openssh)
        XCTAssertEqual(actual.auto.reasons, [.gssapi])
        XCTAssertFalse(actual.sshcore.available)
        XCTAssertTrue(actual.openssh.available)
        let sent = try await server.request(route)
        XCTAssertEqual(try ContractJSONValue.parse(sent.body), try ContractJSONValue.parse(request))

        await server.enqueue(
            "POST /v1/conn/test",
            .response(status: "400 Bad Request", body: try wireFixture("q48/error.openssh-required.json"))
        )
        do {
            _ = try await client.maintenance.test(target, requestContext: .init(source: .background))
            XCTFail("Expected OpenSSH requirement")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .opensshRequired)
            XCTAssertTrue(error.engineReasons.contains(.gssapi))
            XCTAssertFalse(error.retryable)
        }
        await client.events.stop()
        await server.stop()
    }

    func testMaintenanceClientDecodesProbeEngine() async throws {
        let server = ConnectionSocketScript()
        let epoch = "engine-epoch"
        await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
        let decoder = AirTTYConnectionJSON.makeDecoder()
        let request = try decoder.decode(AirTTYTestRequest.self, from: wireFixture("test.request.json"))
        let response = try wireFixture("test.response.json")
        await server.enqueue("POST /v1/conn/test", .response(body: response))
        let client = ConnectionClient(transport: server)

        let report = try await client.maintenance.test(
            request.target,
            timeoutSeconds: request.timeoutSeconds,
            interactive: request.interactive ?? true,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(report, try decoder.decode(AirTTYProbeReport.self, from: response))
        XCTAssertEqual(report.engine, .sshcore)
        await client.events.stop()
        await server.stop()
    }

    #if DEBUG
    func testFakeMaintenanceScriptsAndRecordsEngineOptions() async throws {
        let service = FakeConnectionService()
        let target = AirTTYConnectionTarget(serverID: "fixture", host: "example.test", username: "tester", engine: .openssh)
        let expected = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYEngineOptions.self, from: wireFixture("q48/engine-options.response.json")
        )
        service.fakeMaintenance.scriptEngineOptionsResults([.success(expected)])

        let options = try await service.maintenance.engineOptions(target: target)
        XCTAssertEqual(options, expected)
        XCTAssertEqual(service.fakeMaintenance.engineOptionsCalls, [target])
        let report = try await service.maintenance.test(target, requestContext: .init(source: .background))
        XCTAssertEqual(report.engine, .openssh)
    }
    #endif
}
