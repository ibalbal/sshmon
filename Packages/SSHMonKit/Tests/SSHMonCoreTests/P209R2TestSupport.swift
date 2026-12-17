import Foundation
import XCTest
@testable import SSHMonCore

/// Standalone provider with counted endpoint reads.
final class P209R2CountingSource: AirTTYCredentialSource, @unchecked Sendable {
    let snapshot: AirTTYAuthSnapshot
    private let credentials: AirTTYEndpointCredentials?
    private let lock = NSLock()
    private var reads: [AirTTYPromptPresenter.Source] = []
    private var valid = true

    init(target: AirTTYConnectionTarget = connectionTestTarget, credentials: AirTTYEndpointCredentials?) {
        snapshot = .standalone(for: target)
        self.credentials = credentials
    }

    var readCount: Int { lock.withLock { reads.count } }
    var lastReadSource: AirTTYPromptPresenter.Source? { lock.withLock { reads.last } }

    func invalidate() { lock.withLock { valid = false } }

    func isCurrent(for target: AirTTYConnectionTarget) -> Bool { lock.withLock { valid } }

    func credentials(
        for prompt: AirTTYCredentialPrompt, target: AirTTYConnectionTarget, context: AirTTYConnectionRequestContext
    ) async throws -> AirTTYEndpointCredentials? {
        lock.withLock {
            reads.append(context.source)
            return valid ? credentials : nil
        }
    }
}

func fixedSource(_ credentials: AirTTYEndpointCredentials?, target: AirTTYConnectionTarget = connectionTestTarget) -> any AirTTYCredentialSource {
    P209R2CountingSource(target: target, credentials: credentials)
}

/// Endpoint prompt matching the immutable declaration under test.
func p209Prompt(_ source: any AirTTYCredentialSource, hop: Int? = nil,
                need: AirTTYCredentialPrompt.Need = .password) -> AirTTYCredentialPrompt {
    let snapshot = source.snapshot
    let binding = snapshot.binding
    let transit = hop.map { binding.jumpHops[$0] }
    let revision = transit.flatMap { snapshot.revisions.hops[$0.id] } ?? snapshot.revisions.target
    return .init(kind: .credential, promptID: UUID().uuidString, flightID: "flight", attemptID: "attempt",
                 requestIDs: ["test"], serverID: binding.serverID,
                 endpoint: .init(index: hop ?? binding.jumpHops.count, role: transit == nil ? "target" : "transit",
                                 recordID: transit?.id ?? binding.serverID, host: transit?.host ?? binding.host,
                                 port: transit?.port ?? binding.port, username: transit?.username ?? binding.username),
                 credentialRevision: revision ?? "", need: [need])
}

/// Synthetic canary material (never real secrets) for R2 retention / wire scans.
enum P209R2Canary {
    static let password = "R2_CANARY_PASSWORD_7f3c"
    static let privateKey = "R2_CANARY_PRIVATE_KEY_91ab"
    static let passphrase = "R2_CANARY_PASSPHRASE_c0de"
    static let hopPassword = "R2_CANARY_HOP_PASSWORD_55aa"
    static var all: [String] { [password, privateKey, passphrase, hopPassword] }

    static var credentials: AirTTYEndpointCredentials {
        AirTTYEndpointCredentials(password: password, privateKeyPEM: privateKey, passphrase: passphrase)
    }
}

let r2TestRoute = "POST /v1/conn/test"

func r2TestReply() throws -> ConnectionScriptReply {
    .response(body: try wireFixture("test.response.json"))
}

func p209R2RetentionScan(_ root: Any, canaries: [String] = P209R2Canary.all) -> [String] {
    var visited = Set<ObjectIdentifier>()
    var hits: [String] = []
    func walk(_ value: Any, path: String, depth: Int) {
        guard depth < 24 else { return }
        if value is AirTTYEndpointCredentials {
            hits.append("\(path):credentialType")
            return
        }
        if let text = value as? String {
            for canary in canaries where text.contains(canary) { hits.append("\(path):canary") }
            return
        }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .class {
            let id = ObjectIdentifier(value as AnyObject)
            guard visited.insert(id).inserted else { return }
        }
        for (index, child) in mirror.children.enumerated() {
            walk(child.value, path: "\(path).\(child.label ?? "[\(index)]")", depth: depth + 1)
        }
    }
    walk(root, path: "$", depth: 0)
    return hits
}

final class P209R2Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

