#if canImport(CoreFoundation)
import CoreFoundation
#endif
import Foundation
import XCTest
@testable import SSHMonCore

// MARK: - Strict Contract Validation Errors

enum ContractValidationError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedJSONNode(path: String, description: String)
    case invalidInjectionPath(String)
    case unknownKeys([String])
    case unexpectedEncodedKeys([String])
    case valueMismatch(path: String, expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedJSONNode(path, desc): return "Unsupported JSON node at \(path): \(desc)"
        case let .invalidInjectionPath(path): return "Cannot inject unknown field at non-object path \(path)"
        case let .unknownKeys(paths): return "Unknown JSON keys detected: \(paths.joined(separator: ", "))"
        case let .unexpectedEncodedKeys(paths): return "Re-encoded JSON introduced unexpected keys: \(paths.joined(separator: ", "))"
        case let .valueMismatch(path, expected, actual): return "JSON value mismatch at \(path): expected \(expected), got \(actual)"
        }
    }
}

// MARK: - Strict JSON Value Representation

enum ContractJSONValue: Equatable, Sendable, CustomStringConvertible {
    case null, bool(Bool), int(Int64), double(Double), string(String)
    case array([ContractJSONValue])
    case object([String: ContractJSONValue])

    static func parse(_ data: Data) throws -> ContractJSONValue {
        try fromRaw(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]), path: "$")
    }

    private static func fromRaw(_ raw: Any, path: String) throws -> ContractJSONValue {
        if raw is NSNull { return .null }
        if let string = raw as? String { return .string(string) }
        if let number = raw as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number as CFNumber) { return .double(number.doubleValue) }
            #else
            if type(of: number) == type(of: NSNumber(value: true)) { return .bool(number.boolValue) }
            let objCType = String(cString: number.objCType)
            if objCType == "f" || objCType == "d" { return .double(number.doubleValue) }
            #endif
            if number.compare(NSNumber(value: Int64.max)) == .orderedDescending
                || number.compare(NSNumber(value: Int64.min)) == .orderedAscending {
                return .double(number.doubleValue)
            }
            return .int(number.int64Value)
        }
        if let array = raw as? [Any] {
            return .array(try array.enumerated().map { try fromRaw($1, path: "\(path)[\($0)]") })
        }
        if let dict = raw as? [String: Any] {
            var parsed: [String: ContractJSONValue] = [:]
            parsed.reserveCapacity(dict.count)
            for (k, v) in dict { parsed[k] = try fromRaw(v, path: "\(path).\(k)") }
            return .object(parsed)
        }
        throw ContractValidationError.unsupportedJSONNode(path: path, description: String(describing: type(of: raw)))
    }

    var description: String {
        switch self {
        case .null: return "null"
        case let .bool(v): return v ? "true" : "false"
        case let .int(v): return "int(\(v))"
        case let .double(v): return "double(\(v))"
        case let .string(v): return "\"\(v)\""
        case let .array(items): return "[\(items.map(\.description).joined(separator: ", "))]"
        case let .object(dict):
            return "{\(dict.keys.sorted().map { "\($0): \(dict[$0]!.description)" }.joined(separator: ", "))}"
        }
    }
}

// MARK: - Optional Recursive Schema Validator

indirect enum StrictJSONSchema: Sendable {
    case any
    case array(element: StrictJSONSchema)
    case object(allowedKeys: Set<String>, properties: [String: StrictJSONSchema] = [:])

    func collectUnknownKeys(in value: ContractJSONValue, path: String = "$") -> [String] {
        switch (self, value) {
        case (.any, _): return []
        case let (.array(el), .array(items)):
            return items.enumerated().flatMap { el.collectUnknownKeys(in: $1, path: "\(path)[\($0)]") }
        case let (.object(allowed, props), .object(dict)):
            return dict.keys.sorted().flatMap { key -> [String] in
                let childPath = "\(path).\(key)"
                if !allowed.contains(key) { return [childPath] }
                if let sub = props[key], let val = dict[key] { return sub.collectUnknownKeys(in: val, path: childPath) }
                return []
            }
        default: return []
        }
    }

    func validate(_ value: ContractJSONValue, path: String = "$") throws {
        let unknown = collectUnknownKeys(in: value, path: path)
        if !unknown.isEmpty { throw ContractValidationError.unknownKeys(unknown) }
    }
}

// MARK: - Golden Fixture Registry Entry

struct GoldenFixtureEntry {
    let filename: String
    let isNullPlaceholder: Bool
    let verifyRoundTrip: (Data, StaticString, UInt) throws -> Void
    let verifyUnknownField: (Data, StaticString, UInt) -> Void

    static func object<T: Codable>(_ filename: String, as type: T.Type) -> GoldenFixtureEntry {
        GoldenFixtureEntry(
            filename: filename,
            isNullPlaceholder: false,
            verifyRoundTrip: { data, file, line in
                do { _ = try ConnectionContractHarness.assertStrictRoundTrip(type, data: data, file: file, line: line) }
                catch { XCTFail("[\(filename)] strict round-trip failed: \(error)", file: file, line: line); throw error }
            },
            verifyUnknownField: { data, file, line in
                ConnectionContractHarness.assertRejectsUnknownField(type, in: data, file: file, line: line)
            }
        )
    }

    static func arrayOfObjects<T: Codable>(_ filename: String, element: T.Type) -> GoldenFixtureEntry {
        GoldenFixtureEntry(
            filename: filename,
            isNullPlaceholder: false,
            verifyRoundTrip: { data, file, line in
                do { _ = try ConnectionContractHarness.assertStrictRoundTrip([T].self, data: data, file: file, line: line) }
                catch { XCTFail("[\(filename)] strict array round-trip failed: \(error)", file: file, line: line); throw error }
            },
            verifyUnknownField: { data, file, line in
                ConnectionContractHarness.assertRejectsUnknownField([T].self, in: data, at: ["0"], file: file, line: line)
            }
        )
    }

    static func nullPlaceholder(_ filename: String) -> GoldenFixtureEntry {
        GoldenFixtureEntry(
            filename: filename,
            isNullPlaceholder: true,
            verifyRoundTrip: { data, file, line in
                XCTAssertEqual(try ContractJSONValue.parse(data), .null, "[\(filename)] expected JSON null", file: file, line: line)
                let trimmed = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertEqual(trimmed, "null", "[\(filename)] expected exact JSON null literal", file: file, line: line)
            },
            verifyUnknownField: { _, _, _ in }
        )
    }
}

// MARK: - Shared Contract Test Harness

enum ConnectionContractHarness {
    static let expectedGoldenCount = 114
    static let expectedRootGoldenCount = 76
    static let expectedNullPlaceholderCount = 14
    private static let rfc3339ToleranceSeconds: TimeInterval = 0.001 + 1e-9

    /// Contract fixture root resolved from `#filePath` (directly reads `mesh/conn/testdata/contract`, no copies).
    static var contractDirectoryURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // SSHMonCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // SSHMonKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("mesh/conn/testdata/contract", isDirectory: true)
    }

    static func loadContractFixture(named filename: String) throws -> Data {
        try Data(contentsOf: contractDirectoryURL.appendingPathComponent(filename, isDirectory: false))
    }

    static func diskGoldenFilenames() throws -> [String] {
        guard let paths = FileManager.default.enumerator(atPath: contractDirectoryURL.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return paths.compactMap { $0 as? String }.filter { $0.hasSuffix(".json") }.sorted()
    }

    static var goldenFixtureRegistry: [GoldenFixtureEntry] {
        [
            .object("p2-11/peer.hello.request.json", as: AirTTYPeerHelloRequest.self),
            .object("p2-11/peer.hello.response.json", as: AirTTYControlHello.self),
            .object("p2-11/peer.open.upgradeRequired.json", as: AirTTYPeerUpgradeResponse.self),
            .arrayOfObjects("p2-11/compat-matrix.json", element: AirTTYCompatRow.self),
            .object("p2-11/error.invalidRequest.malformedProtocolHeader.json", as: AirTTYConnError.self),
            .object("p2-11/error.upgradeRequired.app.json", as: AirTTYConnError.self),
            .object("p2-11/error.upgradeRequired.localNetd.json", as: AirTTYConnError.self),
            .object("p2-11/error.upgradeRequired.peerNetd.json", as: AirTTYConnError.self),
            .object("p2-11/hello.response.degraded.json", as: AirTTYControlHello.self),
            .object("p2-11/hello.response.json", as: AirTTYControlHello.self),
            .object("plan.request.json", as: AirTTYTarget.self),
            .object("plan.local.request.json", as: AirTTYTarget.self),
            .object("plan.response.json", as: AirTTYRoutePlan.self),
            .object("ticket.pty.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.exec.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.monitor.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.sftp.request.json", as: AirTTYTicketRequest.self),
            .object("ticket.response.json", as: AirTTYTicketResponse.self),
            .object("stream.request.json", as: AirTTYStreamParameters.self),
            .object("stream.exec.route.json", as: AirTTYRoute.self),
            .object("stream.pty.route.json", as: AirTTYPTYControlMessage.self),
            .object("pty-session-control.json", as: AirTTYPTYControlMessage.self),
            .object("p1-03g/pty-overflow-reset.json", as: AirTTYPTYControlMessage.self),
            .object("p2/ticket.pty.labels.request.json", as: AirTTYTicketRequest.self),
            .object("p2/pty-sessions.list.response.json", as: AirTTYPTYSessionList.self),
            .object("p2/pty-sessions.list.peer.response.json", as: AirTTYPTYSessionList.self),
            .object("p2/pty-sessions.patch.request.json", as: AirTTYPTYSessionRename.self),
            .object("p2/pty-sessions.patch.response.json", as: AirTTYPTYSessionInfo.self),
            .object("p2/pty-sessions.delete.error.json", as: AirTTYConnError.self),
            .object("p2/events.ptySession.json", as: AirTTYPTYSessionInfo.self),
            .object("p2/events.ptySessionRemoved.json", as: AirTTYPTYSessionRemoved.self),
            .object("p2/pty.control.session.replay.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.shellReplaced.json", as: AirTTYPTYControlMessage.self),
            .object("p2/pty.control.inputDropped.json", as: AirTTYPTYControlMessage.self),
            .object("q41/pty.error.json", as: AirTTYPTYControlMessage.self),
            .object("q41/exec.exit.json", as: AirTTYExecExitPayload.self),
            .object("q41/exec.timeout.json", as: AirTTYExecExitPayload.self),
            .object("q41/exec.output-limit.json", as: AirTTYExecExitPayload.self),
            .object("q41/exec.error.json", as: AirTTYExecExitPayload.self),
            .object("q41/monitor.error.json", as: AirTTYMonitorFailure.self),
            .object("stream.monitor.route.json", as: AirTTYMonitorRouteMessage.self),
            .object("events.prompt.json", as: AirTTYPrompt.self),
            .object("events.prompt.hostKeyChanged.json", as: AirTTYPrompt.self),
            .object("events.prompt.challenge.json", as: AirTTYPrompt.self),
            .object("events.promptClosed.json", as: AirTTYPromptClosedEvent.self),
            .object("events.route.json", as: AirTTYRouteEvent.self),
            .object("events.state.json", as: AirTTYStateEvent.self),
            .object("events.state.reconnecting.json", as: AirTTYStateEvent.self),
            .object("events.state.closed.json", as: AirTTYStateEvent.self),
            .object("q36/events.state.failed.json", as: AirTTYStateEvent.self),
            .object("q38/events.snapshot.json", as: AirTTYSnapshotBoundary.self),
            .object("q38/events.snapshotEnd.json", as: AirTTYSnapshotBoundary.self),
            .object("q51/daemon-status-event.json", as: AirTTYDaemonStatusEvent.self),
            .object("prompts.request.json", as: AirTTYPromptAnswer.self),
            .object("prompts.challenge.request.json", as: AirTTYPromptAnswer.self),
            .object("prompts.cancel.request.json", as: AirTTYPromptAnswer.self),
            .arrayOfObjects("trust.get.response.json", element: AirTTYTrustEntry.self),
            .object("trust.post.request.json", as: AirTTYTrustAcceptRequest.self),
            .object("trust.delete.request.json", as: AirTTYTrustDeleteRequest.self),
            .object("trust.remove.not-found.response.json", as: AirTTYConnError.self),
            .object("environment.request.json", as: AirTTYEnvironmentRequest.self),
            .object("preferences.get.response.json", as: AirTTYConnectionPreferences.self),
            .object("preferences.get.ios.response.json", as: AirTTYConnectionPreferences.self),
            .object("preferences.put.request.json", as: AirTTYConnectionPreferences.self),
            .object("preferences.put.response.json", as: AirTTYConnectionPreferences.self),
            .object("forwards.status.request.json", as: AirTTYForwardsStatusQuery.self),
            .object("forwards.status.response.json", as: AirTTYForwardsStatusResponse.self),
            .object("forwards.sync.request.json", as: AirTTYForwardsSyncRequest.self),
            .object("forwards.sync.response.json", as: AirTTYForwardsSyncResponse.self),
            .object("forwards.sync.mesh.response.json", as: AirTTYForwardsSyncResponse.self),
            .object("forwards.sync.openssh.response.json", as: AirTTYForwardsSyncResponse.self),
            .object("sessions.close.response.json", as: AirTTYSessionCloseResponse.self),
            .object("servers.evict.response.json", as: AirTTYEvictResponse.self),
            .object("test.request.json", as: AirTTYTestRequest.self),
            .object("test.response.json", as: AirTTYProbeReport.self),
            .object("test.mesh.response.json", as: AirTTYProbeReport.self),
            .object("test.openssh.response.json", as: AirTTYProbeReport.self),
            .object("deploy-key.mesh.response.json", as: AirTTYConnError.self),
            .object("q48/engine-options.request.json", as: AirTTYEngineOptionsRequest.self),
            .object("q48/engine-options.response.json", as: AirTTYEngineOptions.self),
            .object("q48/error.openssh-required.json", as: AirTTYConnError.self),
            .object("q48/error.openssh-unsupported.json", as: AirTTYConnError.self),
            .object("q48/error.mesh-peer.json", as: AirTTYConnError.self),
            .object("keygen.request.json", as: AirTTYKeygenRequest.self),
            .object("keygen.response.json", as: AirTTYGeneratedKeyPair.self),
            .object("deploy-key.request.json", as: AirTTYDeployKeyRequest.self),
            .object("deploy-key.response.json", as: AirTTYDeployKeyResult.self),
            .object("cwd.request.json", as: AirTTYCWDRequest.self),
            .object("cwd.response.json", as: AirTTYCWDResponse.self),
            .object("agents.response.json", as: AirTTYAgentsResponse.self),
            .object("error.response.json", as: AirTTYConnError.self),
            .object("q36/error.response.json", as: AirTTYConnError.self),
            .object("reconnect-policy.json", as: AirTTYReconnectPolicy.self),
            .object("route-info.local.json", as: AirTTYRoute.self),
            .object("route-info.direct.json", as: AirTTYRoute.self),
            .object("route-info.lan.json", as: AirTTYRoute.self),
            .object("route-info.meshDirect.json", as: AirTTYRoute.self),
            .object("route-info.meshDirect.peer.json", as: AirTTYRoute.self),
            .object("route-info.meshRelay.json", as: AirTTYRoute.self),
            .object("route-info.jump.json", as: AirTTYRoute.self),
            .nullPlaceholder("events.request.json"),
            .nullPlaceholder("prompts.response.json"),
            .nullPlaceholder("trust.get.request.json"),
            .nullPlaceholder("trust.post.response.json"),
            .nullPlaceholder("trust.delete.response.json"),
            .nullPlaceholder("trust.remove.request.json"),
            .nullPlaceholder("trust.remove.response.json"),
            .nullPlaceholder("environment.response.json"),
            .nullPlaceholder("preferences.get.request.json"),
            .nullPlaceholder("sessions.close.request.json"),
            .nullPlaceholder("sessions.reconnect.request.json"),
            .nullPlaceholder("sessions.reconnect.response.json"),
            .nullPlaceholder("servers.evict.request.json"),
            .nullPlaceholder("agents.request.json"),
        ]
    }

    static func collectUnknownKeyPaths(
        original: ContractJSONValue, reencoded: ContractJSONValue,
        allowNull: Bool = false, allowedNullKeysByPath: [String: Set<String>] = [:], path: String = "$"
    ) -> [String] {
        switch (original, reencoded) {
        case let (.object(orig), .object(reenc)):
            var unknown: [String] = []
            for key in orig.keys.sorted() {
                let child = "\(path).\(key)"
                let origVal = orig[key]!
                if let reencVal = reenc[key] {
                    unknown.append(contentsOf: collectUnknownKeyPaths(
                        original: origVal, reencoded: reencVal,
                        allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath, path: child
                    ))
                } else if origVal == .null, isPermittedDroppedNull(key: key, parentPath: path, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath) {
                    continue
                } else {
                    unknown.append(child)
                }
            }
            return unknown
        case let (.array(orig), .array(reenc)):
            return (0..<min(orig.count, reenc.count)).flatMap {
                collectUnknownKeyPaths(
                    original: orig[$0], reencoded: reenc[$0],
                    allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath, path: "\(path)[\($0)]"
                )
            }
        default: return []
        }
    }

    private static func isPermittedDroppedNull(
        key: String, parentPath: String, allowNull: Bool, allowedNullKeysByPath: [String: Set<String>]
    ) -> Bool {
        if let allowed = allowedNullKeysByPath[parentPath], allowed.contains(key) { return true }
        return allowNull && allowedNullKeysByPath.isEmpty
    }

    static func firstSemanticMismatch(
        actual: ContractJSONValue, expected: ContractJSONValue, path: String = "$",
        allowNull: Bool = false, allowedNullKeysByPath: [String: Set<String>] = [:]
    ) -> ContractValidationError? {
        switch (actual, expected) {
        case (.null, .null): return nil
        case let (.bool(l), .bool(r)):
            return l == r ? nil : .valueMismatch(path: path, expected: expected.description, actual: actual.description)
        case let (.int(l), .int(r)):
            return l == r ? nil : .valueMismatch(path: path, expected: expected.description, actual: actual.description)
        case let (.double(l), .double(r)):
            return (l.isFinite && r.isFinite && l == r) ? nil : .valueMismatch(path: path, expected: expected.description, actual: actual.description)
        case let (.string(l), .string(r)):
            if l == r { return nil }
            if let ld = AirTTYConnectionJSON.parseRFC3339(l), let rd = AirTTYConnectionJSON.parseRFC3339(r),
               abs(ld.timeIntervalSince(rd)) <= rfc3339ToleranceSeconds { return nil }
            return .valueMismatch(path: path, expected: expected.description, actual: actual.description)
        case let (.array(l), .array(r)):
            guard l.count == r.count else {
                return .valueMismatch(path: "\(path).count", expected: "\(r.count)", actual: "\(l.count)")
            }
            for i in l.indices {
                if let err = firstSemanticMismatch(actual: l[i], expected: r[i], path: "\(path)[\(i)]", allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath) {
                    return err
                }
            }
            return nil
        case let (.object(act), .object(exp)):
            let unknown = collectUnknownKeyPaths(original: expected, reencoded: actual, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath, path: path)
            if !unknown.isEmpty { return .unknownKeys(unknown) }
            let extra = act.keys.filter { exp[$0] == nil }.sorted().map { "\(path).\($0)" }
            if !extra.isEmpty { return .unexpectedEncodedKeys(extra) }
            for key in act.keys.sorted() {
                if let expVal = exp[key],
                   let err = firstSemanticMismatch(actual: act[key]!, expected: expVal, path: "\(path).\(key)", allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath) {
                    return err
                }
            }
            return nil
        default:
            return .valueMismatch(path: path, expected: expected.description, actual: actual.description)
        }
    }

    static func assertSemanticallyEqual(
        _ actual: ContractJSONValue, _ expected: ContractJSONValue, path: String = "$",
        allowNull: Bool = false, allowedNullKeysByPath: [String: Set<String>] = [:],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        if let err = firstSemanticMismatch(actual: actual, expected: expected, path: path, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath) {
            XCTFail(err.localizedDescription, file: file, line: line)
        }
    }

    static func strictDecode<T: Codable>(
        _ type: T.Type, from data: Data, allowNull: Bool = false,
        allowedNullKeysByPath: [String: Set<String>] = [:], schema: StrictJSONSchema? = nil,
        includeFractionalSeconds: Bool = true
    ) throws -> T {
        let original = try ContractJSONValue.parse(data)
        if let schema { try schema.validate(original) }
        let decoded = try AirTTYConnectionJSON.makeDecoder().decode(T.self, from: data)
        let reencodedData = try AirTTYConnectionJSON.makeEncoder(includeFractionalSeconds: includeFractionalSeconds, sortedKeys: true).encode(decoded)
        let reencoded = try ContractJSONValue.parse(reencodedData)
        let unknown = collectUnknownKeyPaths(original: original, reencoded: reencoded, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath)
        if !unknown.isEmpty { throw ContractValidationError.unknownKeys(unknown) }
        if let mismatch = firstSemanticMismatch(actual: reencoded, expected: original, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath) {
            throw mismatch
        }
        return decoded
    }

    @discardableResult
    static func assertStrictRoundTrip<T: Codable>(
        _ type: T.Type, data: Data, allowNull: Bool = false,
        allowedNullKeysByPath: [String: Set<String>] = [:], schema: StrictJSONSchema? = nil,
        includeFractionalSeconds: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) throws -> T {
        do {
            return try strictDecode(type, from: data, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath, schema: schema, includeFractionalSeconds: includeFractionalSeconds)
        } catch let error as ContractValidationError {
            XCTFail(error.localizedDescription, file: file, line: line)
            throw error
        }
    }

    static func assertRejectsUnknownField<T: Codable>(
        _ type: T.Type, in data: Data, key: String = "__unknownContractField__", value: Any = "unexpected",
        at objectPath: [String] = [], allowNull: Bool = false, allowedNullKeysByPath: [String: Set<String>] = [:],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            let raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let (mutated, expectedPath) = try injectField(into: raw, path: objectPath[...], key: key, value: value, currentJSONPath: "$")
            let mutatedData = try JSONSerialization.data(withJSONObject: mutated, options: [.fragmentsAllowed])
            do {
                _ = try strictDecode(type, from: mutatedData, allowNull: allowNull, allowedNullKeysByPath: allowedNullKeysByPath)
                XCTFail("Expected strictDecode to reject unknown key \(expectedPath)", file: file, line: line)
            } catch let error as ContractValidationError {
                XCTAssertEqual(error, .unknownKeys([expectedPath]), file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected error while injecting unknown key \(key): \(error)", file: file, line: line)
        }
    }

    private static func injectField(
        into node: Any, path: ArraySlice<String>, key: String, value: Any, currentJSONPath: String
    ) throws -> (mutated: Any, injectedJSONPath: String) {
        guard let segment = path.first else {
            guard var dict = node as? [String: Any] else { throw ContractValidationError.invalidInjectionPath(currentJSONPath) }
            dict[key] = value
            return (dict, "\(currentJSONPath).\(key)")
        }
        let rest = path.dropFirst()
        if var dict = node as? [String: Any], let child = dict[segment] {
            let (updated, injectedPath) = try injectField(into: child, path: rest, key: key, value: value, currentJSONPath: "\(currentJSONPath).\(segment)")
            dict[segment] = updated
            return (dict, injectedPath)
        }
        if var array = node as? [Any], let index = Int(segment), array.indices.contains(index) {
            let (updated, injectedPath) = try injectField(into: array[index], path: rest, key: key, value: value, currentJSONPath: "\(currentJSONPath)[\(index)]")
            array[index] = updated
            return (array, injectedPath)
        }
        throw ContractValidationError.invalidInjectionPath("\(currentJSONPath).\(segment)")
    }
}

struct AirTTYCompatRow: Codable {
    let name: String
    let local: AirTTYProtocolHandshake
    let remote: AirTTYProtocolHandshake
    let result: AirTTYCompatResult
}

private struct AirTTYPeerHelloRequest: Codable {
    let kind: String
    let controlProtocol: String
}

private struct AirTTYPeerUpgradeResponse: Codable {
    let ok: Bool
    let error: String
    let errorCode: AirTTYConnectionErrorCode
    let upgrade: AirTTYUpgrade
}
