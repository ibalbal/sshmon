#if DEBUG
import Foundation

extension NSLock {
    func airttySync<T>(_ body: () throws -> T) rethrows -> T { lock(); defer { unlock() }; return try body() }
}

func airttyPopFirst<T>(_ queue: inout [T]) -> T? { queue.isEmpty ? nil : queue.removeFirst() }

/// Mirror production declaration and freshness checks without opening any credential store.
func airttyFakeTarget(
    _ target: AirTTYConnectionTarget, source: (any AirTTYCredentialSource)?, enabled: Bool = true
) throws -> AirTTYConnectionTarget {
    try Task.checkCancellation()
    let operation = AirTTYProviderOperation(target: target, source: source, enabled: enabled)
    guard operation.valid else {
        throw AirTTYConnError.authRequired(.configChanged, message: "the authentication configuration changed")
    }
    return operation.target
}

extension FakeConnectionService {
    public struct OpenedPTYRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYConnectionTarget
        public let size: TerminalSize
        public let term: String
        public let name: String?
        public let labels: [String: String]
        public let resume: AirTTYPTYResume?
        public let interactive: Bool

        public init(
            sessionID: String,
            target: AirTTYConnectionTarget,
            size: TerminalSize,
            term: String,
            name: String? = nil,
            labels: [String: String] = [:],
            resume: AirTTYPTYResume? = nil,
            interactive: Bool = true
        ) {
            self.sessionID = sessionID
            self.target = target
            self.size = size
            self.name = name
            self.labels = labels
            self.term = term
            self.resume = resume
            self.interactive = interactive
        }
    }

    public struct OpenedExecRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYConnectionTarget
        public let command: String
        public let timeoutSeconds: Int
        public let interactive: Bool

        public init(
            sessionID: String,
            target: AirTTYConnectionTarget,
            command: String,
            timeoutSeconds: Int = AirTTYConnectionWireConstants.execDefaultTimeoutSeconds,
            interactive: Bool = true
        ) {
            self.sessionID = sessionID
            self.target = target
            self.command = command
            self.timeoutSeconds = timeoutSeconds
            self.interactive = interactive
        }
    }

    public struct OpenedSFTPRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYConnectionTarget
        public let interactive: Bool

        public init(
            sessionID: String,
            target: AirTTYConnectionTarget,
            interactive: Bool = true
        ) {
            self.sessionID = sessionID
            self.target = target
            self.interactive = interactive
        }
    }

    public struct OpenedMonitorRequest: Equatable, Sendable {
        public let sessionID: String
        public let target: AirTTYConnectionTarget
        public let options: AirTTYMonitorOptions
        public let interactive: Bool

        public init(
            sessionID: String,
            target: AirTTYConnectionTarget,
            options: AirTTYMonitorOptions = AirTTYMonitorOptions(),
            interactive: Bool = true
        ) {
            self.sessionID = sessionID
            self.target = target
            self.options = options
            self.interactive = interactive
        }
    }

    public struct RecordedForwardSync: Equatable, Sendable {
        public let serverID: String
        public let target: AirTTYConnectionTarget?
        public let rules: [ForwardSpec]
        public let sessionID: String?
        public let interactive: Bool

        public init(
            serverID: String,
            target: AirTTYConnectionTarget?,
            rules: [ForwardSpec],
            sessionID: String? = nil,
            interactive: Bool = true
        ) {
            self.serverID = serverID
            self.target = target
            self.rules = rules
            self.sessionID = sessionID
            self.interactive = interactive
        }
    }

    public struct RecordedPromptAnswer: Equatable, Sendable {
        public let promptID: String
        public let answer: AirTTYPromptAnswer

        public init(promptID: String, answer: AirTTYPromptAnswer) {
            self.promptID = promptID
            self.answer = answer
        }
    }

    public struct ScriptedPTYMetadata: Equatable, Sendable {
        public let ptySessionID: String?
        public let resumed: Bool
        public let replayFrom: UInt64?
        public let replayUntil: UInt64?
        public let shellGeneration: UInt64
        public let control: AirTTYPTYControlState
        public let accessScope: AirTTYAttachAccessScope?
        public let detachOffset: UInt64
        public let exitCode: Int32?

        public init(
            ptySessionID: String? = nil,
            resumed: Bool = false,
            replayFrom: UInt64? = nil,
            replayUntil: UInt64? = nil,
            shellGeneration: UInt64 = 1,
            control: AirTTYPTYControlState = .init(role: .controller, writeMode: "exclusive"),
            accessScope: AirTTYAttachAccessScope? = .owner,
            detachOffset: UInt64 = 0,
            exitCode: Int32? = 0
        ) {
            self.ptySessionID = ptySessionID
            self.resumed = resumed
            self.replayFrom = replayFrom
            self.replayUntil = replayUntil
            self.shellGeneration = shellGeneration
            self.control = control
            self.accessScope = accessScope
            self.detachOffset = detachOffset
            self.exitCode = exitCode
        }
    }

    public enum Operation: Hashable, Sendable {
        case plan, openPTY, openExec, openSFTP, openMonitor
        case syncForwards, forwardStatuses, respond, reconnectNow, evictIdle
    }
}

extension FakeConnectionMaintenanceService {
    public struct TestCall: Equatable, Sendable {
        public let target: AirTTYConnectionTarget
        public let sessionID: String?
        public let timeoutSeconds: Int?
        public let interactive: Bool
        public init(
            target: AirTTYConnectionTarget,
            sessionID: String? = nil,
            timeoutSeconds: Int? = nil,
            interactive: Bool = true
        ) {
            self.target = target
            self.sessionID = sessionID
            self.timeoutSeconds = timeoutSeconds
            self.interactive = interactive
        }
    }

    public struct KeygenCall: Equatable, Sendable {
        public let comment: String
        public let savePath: String?
        public let overwrite: Bool
        public init(comment: String, savePath: String? = nil, overwrite: Bool = false) {
            self.comment = comment; self.savePath = savePath; self.overwrite = overwrite
        }
    }

    public struct DeployKeyCall: Equatable, Sendable {
        public let target: AirTTYConnectionTarget
        public let publicKey: String
        public let sessionID: String?
        public let interactive: Bool
        public init(
            target: AirTTYConnectionTarget,
            publicKey: String,
            sessionID: String? = nil,
            interactive: Bool = true
        ) {
            self.target = target
            self.publicKey = publicKey
            self.sessionID = sessionID
            self.interactive = interactive
        }
    }
}
#endif
