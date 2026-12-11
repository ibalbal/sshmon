import Foundation
import ImageIO
import Observation
import SSHMonCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import SSHMonSSHMac
import SSHMonTestSupport
@testable import SSHMonApp
#else
import UIKit
#endif

/// Shared by the direct App test host and the iPhone cbridge test app.
@MainActor
enum AirTTYConcurrentAuthenticationScenario {
    private enum Verified: Sendable {
        case prompts([AirTTYPromptKind])
        case terminal(String)
        case files(String)
        case fleet(String)
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) { self.description = description }
    }

    private struct RecordingStore: AirTTYCredentialStore {
        let store: any AirTTYCredentialStore
        let writes: AsyncStream<AirTTYCredentialRef>.Continuation

        var isAvailable: Bool { store.isAvailable }

        func save(password: String, for reference: AirTTYCredentialRef) throws {
            try store.save(password: password, for: reference)
            writes.yield(reference)
        }
    }

    private enum PasswordChoice {
        case doNotRemember
        case remember
        case useSaved
    }

    private static let fixturePassword = "loopback-fixture-password"

    static func run(
        _ service: ConnectionClient, port: Int, evidence: URL?, platform: String
    ) async throws -> String {
        let model = AirTTYConnectionPresentation.shared
        let serverID = UUID()
        let reference = AirTTYCredentialRef.server(serverID)
        let storeService = "com.airtty.concurrent-auth.\(serverID.uuidString)"
        #if os(macOS)
        let store = CredentialsStore(service: storeService, allowInteraction: false)
        #else
        let store = MobileKeychainStore(service: storeService)
        #endif
        let writes = AsyncStream<AirTTYCredentialRef>.makeStream()
        model.observe(service, credentialStore: RecordingStore(store: store, writes: writes.continuation))
        defer { writes.continuation.finish() }
        let server = ServerDefinition(
            id: serverID, host: "127.0.0.1", port: port, username: "fixture",
            authentication: .password, identityAgent: "none", usesSSHConfig: false
        )
        let configuration = server.sshConfiguration()
        let target = try configuration.connectionTarget { _ in .init(identityAgent: "none") }
        guard target.credentialRef == reference else { throw Failure("Missing configured Keychain owner") }
        let initial = try await runRound(
            service, target: target, expected: [.hostKeyUnknown, .password],
            choice: .doNotRemember, evidence: evidence
        )
        print("\(platform) initial connection: \(initial)")
        guard store.isAvailable else { throw Failure("Fixture Keychain is unavailable") }
        func savedPassword() throws -> String? {
            #if os(macOS)
            try store.readPassword(for: reference)
            #else
            store.readPassword(for: reference)
            #endif
        }
        guard try savedPassword() == nil else {
            throw Failure("Keychain contains a password after leaving Remember off")
        }

        try await evictFixtureConnection(service, target: target)
        do {
            let promptedAgain = try await runRound(service, target: target, expected: [.password], choice: .remember)
            let written = try await nextAirTTYTestEvent(writes.stream, "write confirmed fixture password to Keychain")
            guard written == reference else { throw Failure("Keychain write used a different credential owner") }
            guard try savedPassword() == fixturePassword else { throw Failure("Confirmed password missing from Keychain") }
            try await evictFixtureConnection(service, target: target)
            #if os(macOS)
            let savedTarget = try configuration.connectionTarget {
                AirTTYConnectionCredentials.resolve(configuration: $0, credentialStore: store)
            }
            #else
            var savedTarget = target
            savedTarget.password = try savedPassword()
            #endif
            let reused = try await runRound(service, target: savedTarget, expected: [], choice: .useSaved)
            try store.deletePassword(for: reference)
            return "\(platform): \(initial) Reconnect after leaving Remember off: \(promptedAgain) "
                + "Reconnect with confirmed Keychain password: \(reused)"
        } catch {
            try store.deletePassword(for: reference)
            throw error
        }
    }

    private static func evictFixtureConnection(_ service: ConnectionClient, target: AirTTYTarget) async throws {
        guard try await service.evictIdle(serverID: target.serverID) == 1 else {
            throw Failure("Expected to evict one shared SSH transport before authenticating again")
        }
    }

    private static func runRound(
        _ service: ConnectionClient, target: AirTTYTarget, expected: [AirTTYPromptKind],
        choice: PasswordChoice, evidence: URL? = nil
    ) async throws -> String {
        let events = await service.events.updates()
        return try await withAirTTYTestDeadline("concurrent Terminal, SFTP and Fleet authentication", timeout: airTTYRealProcessTestHangLimit) {
            try await verify(service, target: target, events: events, expected: expected, choice: choice, evidence: evidence)
        }
    }

    private static func verify(
        _ service: ConnectionClient, target: AirTTYTarget, events: AsyncStream<ConnectionEventState>,
        expected: [AirTTYPromptKind], choice: PasswordChoice, evidence: URL?
    ) async throws -> String {
        try await withThrowingTaskGroup(of: Verified.self) { group in
            group.addTask { .terminal(try await verifyTerminal(service, target: target)) }
            group.addTask { .files(try await verifyFiles(service, target: target)) }
            group.addTask { .fleet(try await verifyFleet(service, target: target)) }
            group.addTask { .prompts(try await verifyPrompts(events, target: target, expected: expected, choice: choice, evidence: evidence)) }

            var prompts: [AirTTYPromptKind] = []
            var sessionIDs: [String] = []
            for try await result in group {
                switch result {
                case .prompts(let kinds): prompts = kinds
                case .terminal(let id):
                    sessionIDs.append(id)
                    print("Concurrent authentication fixture: terminal echo ready")
                case .files(let id):
                    sessionIDs.append(id)
                    print("Concurrent authentication fixture: SFTP listing ready")
                case .fleet(let id):
                    sessionIDs.append(id)
                    print("Concurrent authentication fixture: Fleet sample ready")
                }
            }
            guard Set(sessionIDs).count == 3, prompts == expected else {
                throw Failure("Expected three ready sessions and broker prompts \(expected), received \(prompts)")
            }
            return "broker=[\(prompts.map(\.rawValue).joined(separator: ", "))], " +
                "Terminal echoed a marker, SFTP listed the fixture root, Fleet decoded a real sample. " +
                "Three distinct session IDs: \(sessionIDs.sorted().joined(separator: ", "))."
        }
    }

    private static func verifyPrompts(
        _ events: AsyncStream<ConnectionEventState>, target: AirTTYTarget,
        expected: [AirTTYPromptKind], choice: PasswordChoice, evidence: URL?
    ) async throws -> [AirTTYPromptKind] {
        var states = events.makeAsyncIterator()
        guard let first = await states.next() else { throw Failure("Connection event stream had no initial state") }
        let initial = Set(first.sessions.keys)
        var issued: Set<String> = []
        var connected: Set<String> = []
        var answered: Set<String> = []
        var kinds: [AirTTYPromptKind] = []
        while let state = await states.next() {
            try Task.checkCancellation()
            issued.formUnion(state.sessions.keys.filter { !initial.contains($0) })
            connected.formUnion(state.sessions.compactMap { id, session in
                !initial.contains(id) && session.state.phase == .connected ? id : nil
            })
            guard state.prompts.count <= 1 else {
                throw Failure("The Go broker exposed simultaneous prompts for the same host")
            }
            if let prompt = state.prompts.values.first, !answered.contains(prompt.id) {
                guard kinds.count < expected.count, prompt.kind == expected[kinds.count],
                      prompt.host == target.host, prompt.port == target.port, prompt.jumpHop == nil else {
                    throw Failure("Unexpected broker prompt \(prompt.kind.rawValue) after \(kinds)")
                }
                // Each request creates a session before upgrading. Keep the fingerprint prompt
                // open until all three requests have issued their tickets.
                guard issued.count == 3 else { continue }
                let item = try await presentedPrompt(prompt.id)
                if let evidence { try capture(item, in: evidence) }
                let response = AirTTYPromptAnswer(
                    accepted: true,
                    secret: prompt.kind == .password ? fixturePassword : nil,
                    remember: prompt.kind == .password ? choice == .remember : nil
                )
                AirTTYConnectionPresentation.shared.answer(response, for: item)
                answered.insert(prompt.id)
                kinds.append(prompt.kind)
            }
            if connected.count == 3, state.prompts.isEmpty, issued.allSatisfy({ id in
                guard let session = state.sessions[id] else { return true }
                return session.state.phase == .closed
            }) { return kinds }
        }
        throw Failure("Connection event stream ended before the authentication scenario completed")
    }

    private static func presentedPrompt(_ promptID: String) async throws -> AirTTYPromptPresenter.Item {
        let model = AirTTYConnectionPresentation.shared
        while !Task.isCancelled {
            let (changes, continuation) = AsyncStream<Void>.makeStream()
            let presentation = withObservationTracking { model.presentation } onChange: {
                continuation.yield(())
                continuation.finish()
            }
            if let current = presentation.current, current.prompt.id == promptID { return current }
            if presentation.current == nil, presentation.waiting.contains(where: { $0.prompt.id == promptID }) {
                model.review()
            }
            for await _ in changes { break }
        }
        throw CancellationError()
    }

    /// Render the production authentication form from the accepted presenter's live item.
    /// Evidence captures the form in the test host, associated with the verified event IDs.
    private static func capture(_ item: AirTTYPromptPresenter.Item, in directory: URL) throws {
        #if os(macOS)
        let width: CGFloat = 540
        #else
        let width: CGFloat = 402
        #endif
        let content = AirTTYAuthenticationPromptView(
            content: .prompt(item.prompt),
            rememberPasswordSupported: AirTTYConnectionPresentation.shared.canRememberPassword(for: item),
            onAnswer: { _ in }
        )
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 16)
            .frame(width: width)
            .background(.white)
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, .large)
        guard let image = captureNative(content, width: width) else { throw Failure("Could not render the live prompt form") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("\(item.prompt.kind.rawValue).png")
        guard let writer = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure("Could not write \(path.lastPathComponent)")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Failure("Could not finish \(path.lastPathComponent)") }
    }

    private static func captureNative(_ content: some View, width: CGFloat) -> CGImage? {
        #if os(macOS)
        let host = NSHostingView(rootView: content.environment(\.controlActiveState, .key))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(x: 0, y: 0, width: width, height: ceil(host.fittingSize.height))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap.cgImage
        #else
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return nil
        }
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        let size = host.sizeThatFits(in: CGSize(width: width, height: 850))
        let bounds = CGRect(origin: .zero, size: CGSize(width: width, height: ceil(size.height)))
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.frame = bounds
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        host.view.frame = bounds
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { context in
            host.view.layer.render(in: context.cgContext)
        }.cgImage
        #endif
    }

    private nonisolated static func verifyTerminal(_ service: ConnectionClient, target: AirTTYTarget) async throws -> String {
        let context = AirTTYConnectionRequestContext(source: .foreground)
        let handle = try await service.openPTY(
            target, size: TerminalSize(cols: 80, rows: 24), term: "xterm-256color", requestContext: context
        )
        do {
            try await handle.write(Data("concurrent-auth-fixture\n".utf8))
            var received = Data()
            let expected = Data("pty-reply:concurrent-auth-fixture".utf8)
            for await chunk in handle.output {
                received.append(chunk)
                if received.range(of: expected) != nil {
                    await handle.close()
                    return handle.sessionID
                }
            }
            throw Failure("The fixture shell ended before echoing the PTY marker")
        } catch {
            await handle.close()
            throw error
        }
    }

    private nonisolated static func verifyFiles(_ service: ConnectionClient, target: AirTTYTarget) async throws -> String {
        let context = AirTTYConnectionRequestContext(source: .foreground)
        let handle = try await service.openSFTP(target, requestContext: context)
        let files = SFTPStreamClient(handle: handle)
        defer { files.close() }
        try await files.performHandshake()
        let root = try await files.realPath(".")
        guard try await files.listDirectory(root).isEmpty else {
            throw Failure("The in-memory SFTP fixture root should be empty")
        }
        return handle.sessionID
    }

    private nonisolated static func verifyFleet(_ service: ConnectionClient, target: AirTTYTarget) async throws -> String {
        let handle = try await service.openMonitor(
            target, options: AirTTYMonitorOptions(basicScript: "airtty fixture monitor"),
            requestContext: .init(source: .background)
        )
        do {
            var lines = handle.lines.makeAsyncIterator()
            guard let first = try await lines.next() else { throw Failure("Fleet returned no sample") }
            var decoder = LinuxFrameDecoder()
            var processor = LinuxMetricsProcessor()
            let frames = try decoder.append(Data((first + "\n").utf8))
            let snapshot = frames.compactMap { processor.process($0, slowHibernated: true) }.first
            guard snapshot?.host?.hostname == "loopback-fixture", snapshot?.cpu?.overallPercent == 17 else {
                throw Failure("Fleet did not decode the fixture hostname and CPU sample")
            }
            await handle.close()
            return handle.sessionID
        } catch {
            await handle.close()
            throw error
        }
    }
}
