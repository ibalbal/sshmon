import Foundation
import XCTest
@testable import SSHMonCore

/// `RemoteTerminalOptions` strict allowlist and table-driven ACC 2.0 `StreamOpenRequest`/`StreamOpenResponse`
/// matrix tests covering all 4 `PEER_PTY` modes and all 9 non-PTY stream kinds (`ACC-00-G`).
final class RemoteAccessStreamContractTests: XCTestCase {
    private let decoder = AirTTYConnectionJSON.makeDecoder()

    private func makeHostOnlineID() throws -> OnlineSessionID {
        try OnlineSessionID(validating: "os-3e8a00112233445566778899aabbccdd")
    }
    private func makeAccessID() throws -> AccessID {
        try AccessID(validating: "ax-3e8a00112233445566778899aabbccdd")
    }
    private func makeBackendID() throws -> BackendID {
        try BackendID(validating: "bk-550e8400-e29b-41d4-a716-446655440002")
    }

    // MARK: - RemoteTerminalOptions Allowlist & Strict JSON

    func testRemoteTerminalOptionsStrictAllowlistAndLocales() throws {
        let validData = try ConnectionContractHarness.loadContractFixture(named: "acc/remote-terminal-options.json")
        let opts = try RemoteTerminalOptions.decodeStrict(from: validData)
        let env = try opts.toEnvironmentMap()
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertEqual(env["COLORTERM"], "truecolor")
        XCTAssertEqual(env["LANG"], "en_US.UTF-8")
        XCTAssertEqual(env["LC_CTYPE"], "zh_CN.utf8")
        XCTAssertEqual(env["LC_ALL"], "C.UTF-8")
        XCTAssertEqual(env["LC_MESSAGES"], "POSIX.UTF-8")

        for okEmpty in ["{}", #"{"term":""}"#, #"{"colorterm":""}"#] {
            let empty = try RemoteTerminalOptions.decodeStrict(from: Data(okEmpty.utf8))
            XCTAssertEqual(empty.effectiveTerm, RemoteTerminalOptions.defaultTerm)
        }
        for badEmptyOrNull in [
            #"{"lang":""}"#, #"{"lc_ctype":""}"#, #"{"lc_all":""}"#, #"{"lc_messages":""}"#,
            #"{"lc_collate":""}"#, #"{"lc_time":""}"#, #"{"lc_numeric":""}"#,
            #"{"lang":null}"#, #"{"lc_all":null}"#, #"{"term":null}"#, #"{"colorterm":null}"#,
        ] {
            XCTAssertThrowsError(try RemoteTerminalOptions.decodeStrict(from: Data(badEmptyOrNull.utf8)), "Should reject \(badEmptyOrNull)")
        }
        for forbiddenKey in [
            "HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
            "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy",
            "SSH_AUTH_SOCK", "AIRTTY_HOOK_TOKEN", "AIRTTY_HOOK_SOCKET",
            "PATH", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES",
            "lc_monetary", "LC_CTYPE", "env",
        ] {
            let raw = "{\"\(forbiddenKey)\":\"value\"}"
            XCTAssertThrowsError(try RemoteTerminalOptions.decodeStrict(from: Data(raw.utf8)), "Should reject \(forbiddenKey)")
        }
        XCTAssertThrowsError(try RemoteTerminalOptions.decodeStrict(from: Data(#"{"term":"xterm","term":"screen"}"#.utf8)))
        XCTAssertThrowsError(try RemoteTerminalOptions.decodeStrict(from: Data(#"{"term":"xterm"} {}"#.utf8)))
        let deeplyNested = String(repeating: #"{"a":"#, count: 70) + "1" + String(repeating: "}", count: 70)
        XCTAssertThrowsError(try RemoteTerminalOptions.decodeStrict(from: Data(deeplyNested.utf8)))

        XCTAssertNoThrow(try RemoteTerminalOptions(term: String(repeating: "a", count: 64)).validate())
        for badTerm in [String(repeating: "a", count: 65), "xterm 256", "xterm;id", "xterm\n"] {
            XCTAssertThrowsError(try RemoteTerminalOptions(term: badTerm).validate())
        }
        for badLocale in [
            "", "UTF-8", "utf8", "C.utf8", "POSIX.utf8", "en_US.ISO8859-1",
            "en_US.UTF-8;id", "aaaa_US.UTF-8", "en_USA.UTF-8", "12_US.UTF-8",
            String(repeating: "a", count: 27) + ".UTF-8",
        ] {
            XCTAssertFalse(RemoteTerminalOptions.isValidUTF8Locale(badLocale), "Should reject locale \(badLocale)")
        }
    }

    // MARK: - Complete Table-Driven ACC 2.0 StreamOpen Matrix (All 4 PTY Modes + All 9 Non-PTY Kinds)

    func testDecodeACCStreamOpenRequestCompleteTableDrivenMatrix() throws {
        let ax = try makeAccessID().rawValue
        let os = try makeHostOnlineID().rawValue
        let bk = try makeBackendID().rawValue

        struct StreamMatrixCase {
            let label: String
            let baseFields: [(String, String)]
            let requiredKeys: [String]
            let validOptionals: [String]
            let rejectedExtras: [String]
        }

        let businessBase: [(String, String)] = [
            ("controlProtocol", #""2.0""#),
            ("accessId", "\"\(ax)\""),
            ("hostOnlineSessionId", "\"\(os)\""),
        ]
        let ptyBase = businessBase + [("kind", #""PEER_PTY""#), ("clientInstanceId", #""ci-1""#)]
        let commonNonPTYRejected = [
            #""cols":0"#, #""rows":0"#, #""attachMode":"""#, #""sessionId":"""#,
            #""clientInstanceId":"""#, #""controlLease":"""#, #""ackedShellGeneration":0"#,
            #""expectedShellGeneration":0"#, #""remoteTerminalOptions":{}"#, #""command":"""#,
            #""args":[]"#, #""cwd":"""#, #""labels":{}"#, #""ringCapacityBytes":0"#,
            #""clientTime":0"#, #""env":{}"#, #""grantTicket":"""#, #""term":"""#,
            #""deviceName":"""#, #""name":"x""#, #""resumable":false,"resumeOffset":0"#,
            #""resumeOffset":0"#, #""resumeBackendId":"\#(bk)""#, #""displayHintDeviceName":"""#,
            #""unknownField":1"#,
        ]

        let cases: [StreamMatrixCase] = [
            StreamMatrixCase(
                label: "PEER_PTY.create",
                baseFields: ptyBase + [("attachMode", #""create""#), ("cols", "120"), ("rows", "36")],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "cols", "rows"],
                validOptionals: [
                    #""remoteTerminalOptions":{"term":"xterm-256color","lang":"en_US.UTF-8"}"#,
                    #""command":"/bin/zsh","args":["-l"],"cwd":"/Users/dev","labels":{"env":"dev"},"ringCapacityBytes":65536,"resumable":true,"displayHintDeviceName":"MacBook""#,
                ],
                rejectedExtras: [
                    #""sessionId":"""#, #""resumeOffset":0"#, #""resumeBackendId":"""#,
                    #""controlLease":"""#, #""ackedShellGeneration":0"#, #""expectedShellGeneration":0"#,
                    #""target":"10.0.0.1:80""#, #""remotePort":80"#, #""clientTime":0"#,
                    #""name":"tab-1""#, #""env":{}"#, #""grantTicket":"""#, #""term":"""#, #""deviceName":"""#,
                    #""remoteTerminalOptions":null"#, #""remoteTerminalOptions":{"term":"xterm","term":"screen"}"#,
                    #""args":null"#, #""cwd":"""#, #""cwd":"/Users/dev/../etc""#,
                    #""command":"""#, #""args":[]"#, #""ringCapacityBytes":0"#,
                    #""displayHintDeviceName":"""#, #""unknownKey":1"#,
                ]
            ),
            StreamMatrixCase(
                label: "PEER_PTY.attach",
                baseFields: ptyBase + [("attachMode", #""attach""#), ("sessionId", #""mpty-1""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"],
                validOptionals: [
                    #""cols":100,"rows":30,"resumable":true,"resumeOffset":0,"resumeBackendId":"\#(bk)","controlLease":"lease-1","ackedShellGeneration":2,"expectedShellGeneration":2,"displayHintDeviceName":"Mac""#,
                ],
                rejectedExtras: [
                    #""remoteTerminalOptions":{}"#, #""command":"""#, #""args":[]"#, #""cwd":"""#,
                    #""labels":{}"#, #""ringCapacityBytes":0"#, #""cols":0,"rows":0"#, #""cols":80"#,
                    #""controlLease":"""#, #""ackedShellGeneration":0"#, #""expectedShellGeneration":0"#,
                    #""resumable":false,"resumeOffset":0"#, #""resumeOffset":0"#, #""controlLease":null"#,
                    #""env":{}"#, #""unknownKey":1"#,
                ]
            ),
            StreamMatrixCase(
                label: "PEER_PTY.takeover",
                baseFields: ptyBase + [("attachMode", #""takeover""#), ("sessionId", #""mpty-1""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"],
                validOptionals: [
                    #""cols":132,"rows":40,"resumable":true,"resumeOffset":4096,"resumeBackendId":"\#(bk)","controlLease":"lease-takeover","ackedShellGeneration":3,"expectedShellGeneration":3,"displayHintDeviceName":"iPad""#,
                ],
                rejectedExtras: [
                    #""remoteTerminalOptions":{}"#, #""command":"/bin/sh""#, #""args":["-c"]"#, #""cwd":"/tmp""#,
                    #""labels":{"k":"v"}"#, #""ringCapacityBytes":1024"#, #""cols":1,"rows":1"#, #""rows":24"#,
                    #""controlLease":"""#, #""ackedShellGeneration":0"#, #""expectedShellGeneration":0"#,
                    #""resumable":false,"resumeBackendId":"\#(bk)""#, #""controlLease":null"#,
                    #""target":"host:22""#, #""remotePort":22"#, #""unknownKey":1"#,
                ]
            ),
            StreamMatrixCase(
                label: "PEER_PTY.observe",
                baseFields: ptyBase + [("attachMode", #""observe""#), ("sessionId", #""mpty-1""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "attachMode", "clientInstanceId", "sessionId"],
                validOptionals: [
                    #""resumable":true,"resumeOffset":0,"resumeBackendId":"\#(bk)","expectedShellGeneration":1,"displayHintDeviceName":"iPhone""#,
                ],
                rejectedExtras: [
                    #""cols":0"#, #""rows":0"#, #""cols":80,"rows":24"#, #""controlLease":"""#,
                    #""ackedShellGeneration":0"#, #""expectedShellGeneration":0"#, #""remoteTerminalOptions":{}"#,
                    #""command":"""#, #""labels":{}"#, #""resumable":false,"resumeOffset":0"#, #""resumeOffset":0"#,
                    #""resumeOffset":null"#, #""unknownKey":1"#,
                ]
            ),
            StreamMatrixCase(
                label: "SUBNET_TCP",
                baseFields: businessBase + [("kind", #""SUBNET_TCP""#), ("target", #""10.0.0.5:080""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "target"],
                validOptionals: [
                    #""resumable":true,"resumeOffset":0,"resumeBackendId":"\#(bk)","displayHintDeviceName":"Mac""#,
                ],
                rejectedExtras: commonNonPTYRejected + [#""remotePort":80"#, #""remotePort":0"#, #""resumable":null"#]
            ),
            StreamMatrixCase(
                label: "STREAM_LOCAL_PORT",
                baseFields: businessBase + [("kind", #""STREAM_LOCAL_PORT""#), ("remotePort", "65535")],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId", "remotePort"],
                validOptionals: [
                    #""resumable":true,"resumeOffset":0,"resumeBackendId":"\#(bk)","displayHintDeviceName":"Mac""#,
                ],
                rejectedExtras: commonNonPTYRejected + [#""target":"127.0.0.1:80""#, #""target":"""#, #""resumable":null"#]
            ),
            StreamMatrixCase(
                label: "PEER_SFTP",
                baseFields: businessBase + [("kind", #""PEER_SFTP""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId"],
                validOptionals: [#""resumable":true,"resumeOffset":0,"resumeBackendId":"\#(bk)","displayHintDeviceName":"Mac""#],
                rejectedExtras: commonNonPTYRejected + [#""target":"""#, #""remotePort":0"#]
            ),
            StreamMatrixCase(
                label: "HOST_SSH",
                baseFields: businessBase + [("kind", #""HOST_SSH""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId"],
                validOptionals: [#""resumable":true,"resumeOffset":128,"resumeBackendId":"\#(bk)""#],
                rejectedExtras: commonNonPTYRejected + [#""target":"host:22""#, #""remotePort":22"#]
            ),
            StreamMatrixCase(
                label: "PEER_METRICS",
                baseFields: businessBase + [("kind", #""PEER_METRICS""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId"],
                validOptionals: [#""displayHintDeviceName":"Mac""#],
                rejectedExtras: commonNonPTYRejected + [#""target":"""#, #""remotePort":0"#]
            ),
            StreamMatrixCase(
                label: "PEER_PTY_CTRL",
                baseFields: businessBase + [("kind", #""PEER_PTY_CTRL""#)],
                requiredKeys: ["controlProtocol", "kind", "accessId", "hostOnlineSessionId"],
                validOptionals: [#""displayHintDeviceName":"Mac""#],
                rejectedExtras: commonNonPTYRejected + [#""target":"""#, #""remotePort":0"#]
            ),
            StreamMatrixCase(
                label: "PEER_HELLO",
                baseFields: [("controlProtocol", #""2.0""#), ("kind", #""PEER_HELLO""#)],
                requiredKeys: ["controlProtocol", "kind"],
                validOptionals: [],
                rejectedExtras: [#""clientTime":0"#, #""accessId":"\#(ax)""#, #""hostOnlineSessionId":"\#(os)""#, #""unknown":1"#]
            ),
            StreamMatrixCase(
                label: "PING_DIAG",
                baseFields: [("controlProtocol", #""2.0""#), ("kind", #""PING_DIAG""#)],
                requiredKeys: ["controlProtocol", "kind"],
                validOptionals: [#""clientTime":1798279200"#],
                rejectedExtras: [#""clientTime":null"#, #""accessId":"\#(ax)""#, #""target":"host:80""#, #""unknown":1"#]
            ),
            StreamMatrixCase(
                label: "ACCESS_REQUEST",
                baseFields: [("controlProtocol", #""2.0""#), ("kind", #""ACCESS_REQUEST""#)],
                requiredKeys: ["controlProtocol", "kind"],
                validOptionals: [],
                rejectedExtras: [#""clientTime":0"#, #""accessId":"""#, #""accessId":"\#(ax)""#, #""unknown":1"#]
            ),
        ]

        func buildJSON(_ fields: [(String, String)], extra: String? = nil) -> String {
            var pairs = fields.map { "\"\($0.0)\":\($0.1)" }
            if let extra { pairs.append(extra) }
            return "{" + pairs.joined(separator: ",") + "}"
        }

        func replaceField(_ fields: [(String, String)], key: String, with value: String) -> String {
            buildJSON(fields.map { $0.0 == key ? ($0.0, value) : $0 })
        }

        for testCase in cases {
            let baseJSON = buildJSON(testCase.baseFields)
            XCTAssertNoThrow(
                try ACCStreamOpenRequest.decodeStrict(from: Data(baseJSON.utf8)),
                "[\(testCase.label)] base payload must decode"
            )
            // 1. Trailing token MUST fail with .trailingJSONToken.
            XCTAssertThrowsError(
                try ACCStreamOpenRequest.decodeStrict(from: Data((baseJSON + " {}").utf8)),
                "[\(testCase.label)] trailing token must fail"
            ) { error in
                XCTAssertEqual(error as? ACCContractError, .trailingJSONToken)
            }
            // 2. Duplicate key (explicitly duplicating first base key) MUST fail with .duplicateJSONKey.
            if let first = testCase.baseFields.first {
                let dupJSON = buildJSON(testCase.baseFields, extra: "\"\(first.0)\":\(first.1)")
                XCTAssertThrowsError(
                    try ACCStreamOpenRequest.decodeStrict(from: Data(dupJSON.utf8)),
                    "[\(testCase.label)] duplicate key \(first.0) must fail"
                ) { error in
                    XCTAssertEqual(error as? ACCContractError, .duplicateJSONKey(first.0))
                }
            }
            // 3. Omitting each required key MUST fail cleanly (not via duplicate key).
            for reqKey in testCase.requiredKeys {
                let omitted = buildJSON(testCase.baseFields.filter { $0.0 != reqKey })
                XCTAssertThrowsError(
                    try ACCStreamOpenRequest.decodeStrict(from: Data(omitted.utf8)),
                    "[\(testCase.label)] omitting required key \"\(reqKey)\" must fail"
                ) { error in
                    if reqKey == "kind" || reqKey == "attachMode" {
                        XCTAssertTrue(error is DecodingError, "[\(testCase.label)] expected DecodingError for missing \(reqKey), got \(error)")
                    } else {
                        XCTAssertEqual(
                            error as? ACCContractError,
                            .missingRequiredField(field: reqKey, context: "ACC 2.0 \(testCase.baseFields.first(where: { $0.0 == "kind" })!.1.replacingOccurrences(of: "\"", with: ""))")
                        )
                    }
                }
                // 4. Replacing each required key in-place with `null` MUST fail with null rejection (never duplicateJSONKey!).
                let replacedNull = replaceField(testCase.baseFields, key: reqKey, with: "null")
                XCTAssertThrowsError(
                    try ACCStreamOpenRequest.decodeStrict(from: Data(replacedNull.utf8)),
                    "[\(testCase.label)] replacing required key \"\(reqKey)\" with null must fail"
                ) { error in
                    XCTAssertNotEqual(error as? ACCContractError, .duplicateJSONKey(reqKey), "[\(testCase.label)] null case must not be masked by duplicateJSONKey")
                    if reqKey == "kind" || reqKey == "attachMode" {
                        XCTAssertTrue(error is DecodingError, "[\(testCase.label)] expected DecodingError for null \(reqKey), got \(error)")
                    } else {
                        XCTAssertEqual(
                            error as? ACCContractError,
                            .nullField(field: reqKey, context: "ACC 2.0 \(testCase.baseFields.first(where: { $0.0 == "kind" })!.1.replacingOccurrences(of: "\"", with: ""))")
                        )
                    }
                }
            }
            // 5. Valid optionals MUST succeed.
            for opt in testCase.validOptionals {
                let withOpt = buildJSON(testCase.baseFields, extra: opt)
                XCTAssertNoThrow(
                    try ACCStreamOpenRequest.decodeStrict(from: Data(withOpt.utf8)),
                    "[\(testCase.label)] valid optional must decode: \(opt)"
                )
            }
            // 6. Forbidden, zero-valued forbidden, optional-null, and unknown extra keys MUST fail.
            for badExtra in testCase.rejectedExtras {
                let badJSON = buildJSON(testCase.baseFields, extra: badExtra)
                XCTAssertThrowsError(
                    try ACCStreamOpenRequest.decodeStrict(from: Data(badJSON.utf8)),
                    "[\(testCase.label)] must reject extra: \(badExtra)"
                )
            }
        }

        // Port boundary checks on SUBNET_TCP and STREAM_LOCAL_PORT (1 and 65535 allowed; 0 and 65536 rejected).
        for okTarget in ["host:1", "host:080", "host:65535", "[::1]:443"] {
            let raw = buildJSON(businessBase + [("kind", #""SUBNET_TCP""#), ("target", "\"\(okTarget)\"")])
            XCTAssertNoThrow(try ACCStreamOpenRequest.decodeStrict(from: Data(raw.utf8)), "SUBNET_TCP should accept \(okTarget)")
        }
        for badTarget in ["", "host:0", "host:65536", "host:-1", ":80", "   :80", "a:b:80", "[::1]80"] {
            let raw = buildJSON(businessBase + [("kind", #""SUBNET_TCP""#), ("target", "\"\(badTarget)\"")])
            XCTAssertThrowsError(try ACCStreamOpenRequest.decodeStrict(from: Data(raw.utf8)), "SUBNET_TCP should reject \(badTarget)")
        }
        for okPort in ["1", "8080", "65535"] {
            let raw = buildJSON(businessBase + [("kind", #""STREAM_LOCAL_PORT""#), ("remotePort", okPort)])
            XCTAssertNoThrow(try ACCStreamOpenRequest.decodeStrict(from: Data(raw.utf8)), "STREAM_LOCAL_PORT should accept \(okPort)")
        }
        for badPort in ["0", "65536", "-1"] {
            let raw = buildJSON(businessBase + [("kind", #""STREAM_LOCAL_PORT""#), ("remotePort", badPort)])
            XCTAssertThrowsError(try ACCStreamOpenRequest.decodeStrict(from: Data(raw.utf8)), "STREAM_LOCAL_PORT should reject \(badPort)")
        }

        XCTAssertNoThrow(try ACCStreamOpenRequest.streamAccessRequest().validate())

        let validPeerResp = ACCStreamOpenResponse(
            ok: false,
            upgrade: AirTTYUpgrade(target: .peerNetd, requiredVersion: "2.0"),
            error: "peer upgrade required",
            errorCode: .upgradeRequired
        )
        XCTAssertNoThrow(try validPeerResp.validate())
        for wrongTarget: AirTTYUpgrade.Target in [.app, .localNetd, .server] {
            let badPeerResp = ACCStreamOpenResponse(
                ok: false,
                upgrade: AirTTYUpgrade(target: wrongTarget, requiredVersion: "2.0"),
                error: "wrong target",
                errorCode: .upgradeRequired
            )
            XCTAssertThrowsError(try badPeerResp.validate())
        }
        for nonPeer in ["deviceRemoved", "devicePendingApproval", "totpRequired", "twoFactorRequired", "impactChanged", "unknown"] {
            XCTAssertThrowsError(try decoder.decode(StreamOpenErrorCode.self, from: Data("\"\(nonPeer)\"".utf8)))
        }
    }
}
