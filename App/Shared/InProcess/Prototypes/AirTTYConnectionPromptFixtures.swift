import Foundation
import SSHMonCore

enum AirTTYPrototypeLanguage: String {
    case english
    case chinese

    var languageCode: String {
        switch self {
        case .english: "en"
        case .chinese: "zh-Hans"
        }
    }

    var locale: Locale { self == .english ? Locale(identifier: "en_US") : Locale(identifier: languageCode) }

    func text(_ key: String, _ arguments: CVarArg...) -> String {
        AirTTYConnectionText.string(key, arguments: arguments, languageCode: languageCode)
    }
}

enum AirTTYConnectionPromptScene {
    case authentication(AirTTYPromptKind, AuthDetail = .standard)
    case revokedKey
    case foregroundQueue
    case backgroundQueue
    case queueDetails
    case reviewingQueue
    case snapshotDismissed
    case status(String, AirTTYConnectionStatus)

    enum AuthDetail { case standard, jump, replace, noKeychain }

    static let snapshots: [Self] = [
        .authentication(.hostKeyUnknown), .authentication(.hostKeyUnknown, .jump),
        .authentication(.hostKeyChanged), .authentication(.hostKeyChanged, .replace), .revokedKey,
        .authentication(.password), .authentication(.password, .noKeychain),
        .authentication(.passphrase), .authentication(.oneTimeCode), .authentication(.challenge),
        .authentication(.externalSign), .foregroundQueue, .backgroundQueue,
        .queueDetails, .reviewingQueue, .snapshotDismissed,
        .status("reconnecting", .reconnecting(queuedBytes: 216, queueFull: false, elapsedSeconds: 8)),
        .status("queue-full", .reconnecting(queuedBytes: 65_536, queueFull: true, elapsedSeconds: 22)),
        .status("service-restarting", .serviceRestarting(queuedBytes: 216)),
        .status("new-session", .sessionReplaced), .status("auth-failed", .authFailed),
        .status("auth-required", .authRequired), .status("offline", .offline),
        .status("loading", .loading), .status("empty", .empty),
    ] + AirTTYDenyReason.allCases.flatMap { reason in
        [
            .status("open-\(reason.rawValue)", .openDenied(reason)),
            .status("terminal-\(reason.rawValue)", .streamDenied(reason, .terminal)),
            .status("sftp-\(reason.rawValue)", .streamDenied(reason, .sftp)),
            .status("fleet-\(reason.rawValue)", .streamDenied(reason, .fleet)),
        ]
    }

    var snapshotPath: String {
        switch self {
        case let .authentication(kind, detail):
            let folder = kind == .hostKeyChanged || kind == .hostKeyUnknown ? "host-key" : "credentials"
            let suffix: String
            switch detail {
            case .standard: suffix = ""
            case .jump: suffix = "-jump"
            case .replace: suffix = "-confirm"
            case .noKeychain: suffix = "-keychain-unavailable"
            }
            return "\(folder)/\(kind.rawValue)\(suffix)"
        case .revokedKey: return "host-key/revoked"
        case .foregroundQueue: return "queue/foreground"
        case .backgroundQueue: return "queue/background"
        case .queueDetails: return "queue/hosts"
        case .reviewingQueue: return "queue/review"
        case .snapshotDismissed: return "queue/snapshot-dismissed"
        case let .status(name, state):
            switch state {
            case .openDenied, .streamDenied: return "denied/\(name)"
            case .empty, .loading, .offline: return "availability/\(name)"
            default: return "reconnect/\(name)"
            }
        }
    }

    var status: AirTTYConnectionStatus? {
        guard case let .status(_, state) = self else { return nil }
        return state
    }

    var surfaces: AirTTYConnectionSurface {
        if case let .streamDenied(_, surface) = status { return surface }
        return .terminal
    }
}

struct AirTTYConnectionPromptFixture {
    static let destination = "deploy@prod-1"
    static let activeTerminal = "ops@staging-2"
    static let denialDetail = AirTTYDenyDetail(
        expiresAt: Date(timeIntervalSince1970: 1_796_979_600),
        revokedAt: Date(timeIntervalSince1970: 1_796_986_260)
    )

    private(set) var presenter = AirTTYPromptPresenter()
    private var prompts: [String: AirTTYPrompt] = [:]
    private var promptRequests: [String: AirTTYPromptRequest] = [:]

    init(scene: AirTTYConnectionPromptScene, language: AirTTYPrototypeLanguage) {
        switch scene {
        case let .authentication(kind, detail):
            enqueue(kind, detail: detail, source: .foreground, language: language)
        case .foregroundQueue, .backgroundQueue, .queueDetails, .reviewingQueue, .snapshotDismissed:
            let background: Bool
            if case .foregroundQueue = scene { background = false } else { background = true }
            enqueue(.password, source: background ? .background : .foreground, language: language)
            enqueue(.hostKeyUnknown, host: "build-4", user: "ci", source: .background, language: language)
            enqueue(.oneTimeCode, host: "edge-3", user: "ops", source: .background, language: language)
            if case .reviewingQueue = scene { presenter.beginReview() }
            if case .snapshotDismissed = scene {
                presenter.beginReview()
                replaceSnapshot()
            }
        case .revokedKey, .status:
            break
        }
    }

    mutating func beginReview() { presenter.beginReview() }
    mutating func deferCurrent() { presenter.deferCurrent() }

    mutating func removePrompt(_ id: String) {
        if let prompt = prompts.removeValue(forKey: id) {
            promptRequests.removeValue(forKey: prompt.sessionID)
        }
        publishSnapshot()
    }

    mutating func replaceSnapshot() {
        if let current = presenter.presentation.current {
            removePrompt(current.prompt.id)
        } else {
            publishSnapshot()
        }
    }

    private mutating func enqueue(
        _ kind: AirTTYPromptKind,
        detail: AirTTYConnectionPromptScene.AuthDetail = .standard,
        host: String = "prod-1",
        user: String = "deploy",
        source: AirTTYPromptPresenter.Source,
        language: AirTTYPrototypeLanguage
    ) {
        let isJump = detail == .jump
        let sessionID = "fixture-session-\(host)"
        let prompt = AirTTYPrompt(
            promptID: "fixture-prompt-\(host)",
            sessionID: sessionID,
            kind: kind,
            host: isJump ? "bastion-2" : host,
            port: 22,
            username: isJump ? "ops" : user,
            keyRef: kind == .passphrase ? "deploy_ed25519" : (kind == .externalSign ? "se://identity/fixture" : nil),
            algorithm: kind == .externalSign ? "ecdsa-sha2-nistp256" : "ssh-ed25519",
            fingerprint: "SHA256:j8Dz4OwQ1r6MdLkX2YSB4UcpzegJCeWvUqK7xtgPNpM",
            title: "",
            instruction: kind == .externalSign
                ? language.text("prompt.touchKey")
                : "",
            promptText: "",
            serverID: host,
            jumpHop: isJump ? 1 : nil,
            previousAlgorithm: "ssh-ed25519",
            previousFingerprint: "SHA256:18EUkkf7jHlF4OcYSvZhh5JL4b2UM3XGdrn7lSxBjPM",
            questions: kind == .challenge ? [
                .init(text: language.text("prompt.accountName"), echo: true),
                .init(text: language.text("prompt.verificationQuestion"), echo: false),
            ] : nil,
            signRequest: kind == .externalSign ? AirTTYExternalSignRequest(
                sessionIdentifier: Data("fixture-session-identifier".utf8).base64EncodedString(),
                user: isJump ? "ops" : user,
                service: "ssh-connection",
                algorithm: "ecdsa-sha2-nistp256",
                keyRef: "se://identity/fixture",
                fingerprint: "SHA256:j8Dz4OwQ1r6MdLkX2YSB4UcpzegJCeWvUqK7xtgPNpM"
            ) : nil
        )
        promptRequests[sessionID] = .init(context: .init(source: source), target: nil)
        prompts[prompt.id] = prompt
        publishSnapshot()
    }

    private mutating func publishSnapshot() {
        presenter.update(.init(prompts: prompts, link: .up(epoch: "preview"), promptRequests: promptRequests))
    }
}
