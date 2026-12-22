import ImageIO
import SSHMonCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor
private enum TerminalSessionManagementContractChecks {
    enum Failure: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case let .failed(msg): msg
            }
        }
    }

    static func runAll() throws {
        try TerminalSessionManagementPrototype.validateFixtures()

        // 1. Silent launch restore: healthy foreground & background phases must emit nil degradedLabel
        guard TerminalSessionManagementRestorePhase.foregroundRestored.degradedLabel == nil else {
            throw Failure.failed("foregroundRestored must be silent")
        }
        guard TerminalSessionManagementRestorePhase.backgroundSavedOnly.degradedLabel == nil else {
            throw Failure.failed("backgroundSavedOnly must be silent")
        }
        guard TerminalSessionManagementRestorePhase.historyOnlyEnded(savedAt: "14:30").degradedLabel == "上次画面 · 14:30" else {
            throw Failure.failed("historyOnlyEnded must show degraded last-screen status")
        }

        // 2. Forget confirmation contract unified with Prototype S
        let runningSpec = TerminalSessionManagementConfirmation.forgetRunning(
            itemID: UUID(), name: "airtty-build"
        ).dialogSpec
        guard let runningSpec, runningSpec.actions.count == 3 else {
            throw Failure.failed("Active forget must present 3 explicit buttons")
        }
        guard runningSpec.actions.contains(where: { $0.title == "取消" && $0.role == .cancel }),
              runningSpec.actions.contains(where: { $0.title == "仅删除历史（进程继续运行）" && $0.role == .defaultAction }),
              runningSpec.actions.contains(where: { $0.title == "结束进程并删除" && $0.role == .destructive }) else {
            throw Failure.failed("Active forget buttons/roles do not match Prototype S")
        }
        guard runningSpec.actions.filter({ $0.role == .defaultAction }).map(\.title) == ["仅删除历史（进程继续运行）"] else {
            throw Failure.failed("Destructive button must never be the default button")
        }

        let endedSpec = TerminalSessionManagementConfirmation.forgetHistory(
            itemID: UUID(), name: "nightly-migration"
        ).dialogSpec
        guard let endedSpec, endedSpec.actions.map(\.title) == ["取消", "删除历史"],
              endedSpec.actions[0].role == .cancel,
              endedSpec.actions[1].role == .destructive else {
            throw Failure.failed("Ended forget must present 取消 / 删除历史")
        }

        // 3. Store forget semantics: history-only keeps active session alive; terminating removes it
        let store = TerminalSessionManagementStore()
        let activeItem = store.localSessions[0]
        store.requestForget(for: activeItem)
        guard case .forgetRunning = store.activeConfirmation else {
            throw Failure.failed("Active reachable session must open 3-button forgetRunning confirmation")
        }
        let offlineItem = TerminalSessionManagementFixtureBank.makeOfflinePreservedItem(
            name: "gpu-train-01", commandSummary: "python · ~/ml/train.py"
        )
        store.requestForget(for: offlineItem)
        guard case .forgetHistory = store.activeConfirmation else {
            throw Failure.failed("Offline session with canTerminate=false must open 2-button forgetHistory confirmation")
        }
        let activeID = activeItem.id
        let activeName = activeItem.name
        store.forgetSession(id: activeID, name: activeName, terminating: false)
        guard let kept = store.localSessions.first(where: { $0.id == activeID }), !kept.hasVerifiedCheckpoint else {
            throw Failure.failed("History-only forget must keep active session running and clear checkpoint")
        }
        store.forgetSession(id: activeID, name: activeName, terminating: true)
        guard !store.localSessions.contains(where: { $0.id == activeID }) else {
            throw Failure.failed("Terminate-and-forget must remove session")
        }
        if let exitedItem = store.remoteSessions.first(where: \.isExited) {
            store.openPrimaryAction(for: exitedItem)
            guard store.lastActionBanner == "正在查看「\(exitedItem.name)」的上次画面" else {
                throw Failure.failed("Primary action on exited item must view last screen")
            }
            store.reconnectNewShell(for: exitedItem)
            guard store.lastActionBanner == "正在为「\(exitedItem.name)」建立新会话" else {
                throw Failure.failed("Reconnect menu action must open a new shell")
            }
        }

        // 4. Capability matrix invariants (zero fake buttons)
        let guestCaps = TerminalSessionManagementCapabilities.resolve(
            hosting: .localDaemon, openerKind: .share, isExited: false,
            hasVerifiedCheckpoint: false, hasPendingRemovalRetry: false
        )
        guard !guestCaps.canAttachOrFocus && !guestCaps.canViewLastScreen && !guestCaps.canRename
                && !guestCaps.canForget && guestCaps.canRevokeShare && guestCaps.canTerminate else {
            throw Failure.failed("Shared guest capabilities violated")
        }

        let retryCaps = TerminalSessionManagementCapabilities.resolve(
            hosting: .localDaemon, openerKind: .thisDevice, isExited: true,
            hasVerifiedCheckpoint: true, hasPendingRemovalRetry: true
        )
        guard retryCaps.canRetryRemoval && !retryCaps.hasMenuActions else {
            throw Failure.failed("Removal retry row must expose only inline retry")
        }

        // 5. Realistic terminal output (no narrator comments in fixtures)
        let bundle = TerminalSessionManagementFixtureBank.makeDefault()
        let allLines = bundle.launchTabs.flatMap(\.panes).flatMap(\.commandSample)
            + bundle.panesByID.values.flatMap(\.commandSample)
        for line in allLines {
            if line.contains("原进程已续接") || line.contains("本地存档已就绪") || line.contains("重新连接") {
                throw Failure.failed("Dev narration leaked into terminal fixture: \(line)")
            }
        }
    }
}

@MainActor
private enum TerminalSessionManagementSnapshots {
    enum Failure: Error {
        case invalidImage(String)
        case identicalVariants(String)
        case noWindow
    }

    private struct Variant {
        let name: String
        let colors: ColorScheme
        let size: DynamicTypeSize
    }

    #if os(iOS)
    private static let largeSize: DynamicTypeSize = .accessibility1
    #else
    private static let largeSize: DynamicTypeSize = .accessibility2
    #endif

    static func export(to output: URL) async throws {
        try TerminalSessionManagementContractChecks.runAll()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let variants = [
            Variant(name: "light-default", colors: .light, size: .large),
            Variant(name: "dark-default", colors: .dark, size: .large),
            Variant(name: "light-large", colors: .light, size: largeSize),
            Variant(name: "dark-large", colors: .dark, size: largeSize),
        ]
        for scene in platformScenes {
            var renders: Set<Data> = []
            for variant in variants {
                let name = "\(scene.fileStem)-\(variant.name).png"
                let image = try await capture(scene, variant: variant)
                let png = try encode(image, name: name)
                guard renders.insert(png).inserted else { throw Failure.identicalVariants(name) }
                try write(png, image: image, name: name, to: output)
            }
        }
    }

    private static var platformScenes: [TerminalSessionManagementScene] {
        #if os(macOS)
        TerminalSessionManagementScene.macScenes
        #else
        UIDevice.current.userInterfaceIdiom == .pad
            ? TerminalSessionManagementScene.ipadScenes
            : TerminalSessionManagementScene.iphoneScenes
        #endif
    }

    private static func write(_ png: Data, image: CGImage, name: String, to output: URL) throws {
        try png.write(to: output.appendingPathComponent(name), options: .atomic)
        print("\(name) \(image.width)×\(image.height) · \(png.count) bytes")
    }

    private static func fixture(_ scene: TerminalSessionManagementScene, variant: Variant) -> some View {
        let root = TerminalSessionManagementPrototype(scene: scene)
            .environment(\.colorScheme, variant.colors)
            .environment(\.dynamicTypeSize, variant.size)
            .environment(\.locale, Locale(identifier: "zh_Hans"))
        #if os(iOS)
        let sizeClass: UserInterfaceSizeClass =
            (UIDevice.current.userInterfaceIdiom == .pad && scene != .ipadNarrowMultitasking) ? .regular : .compact
        return root.environment(\.horizontalSizeClass, sizeClass)
        #else
        return root
        #endif
    }

    private static func capture(
        _ scene: TerminalSessionManagementScene, variant: Variant
    ) async throws -> CGImage {
        #if os(iOS)
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw Failure.noWindow
        }
        let captureSize = iosCaptureSize(for: scene, sceneBounds: windowScene.coordinateSpace.bounds.size)
        let bounds = CGRect(origin: .zero, size: captureSize)
        let snapshotWindow = UIWindow(windowScene: windowScene)
        snapshotWindow.frame = bounds
        snapshotWindow.bounds = bounds
        snapshotWindow.overrideUserInterfaceStyle = variant.colors == .dark ? .dark : .light
        let host = UIHostingController(rootView: fixture(scene, variant: variant)
            .frame(width: captureSize.width, height: captureSize.height))
        host.view.backgroundColor = .systemGroupedBackground
        host.view.frame = bounds
        snapshotWindow.rootViewController = host
        snapshotWindow.makeKeyAndVisible()
        defer { snapshotWindow.isHidden = true }
        snapshotWindow.setNeedsLayout()
        snapshotWindow.layoutIfNeeded()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        await TerminalSessionManagementDisplayCommit.wait()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let captured = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            snapshotWindow.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        guard let image = captured.cgImage,
              image.width == Int(bounds.width * format.scale),
              image.height == Int(bounds.height * format.scale) else {
            throw Failure.invalidImage(scene.fileStem)
        }
        return image
        #else
        _ = NSApplication.shared
        let size = macCaptureSize(for: scene, isLarge: variant.size.isAccessibilitySize)
        let bounds = CGRect(origin: .zero, size: size)
        let content = fixture(scene, variant: variant)
            .frame(width: size.width, height: size.height)
            .environment(\.controlActiveState, .key)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: variant.colors == .dark ? .darkAqua : .aqua)
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw Failure.invalidImage(scene.fileStem)
        }
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let image = bitmap.cgImage,
              image.width == Int(size.width),
              image.height == Int(size.height) else {
            throw Failure.invalidImage(scene.fileStem)
        }
        return image
        #endif
    }

    #if os(iOS)
    private static func iosCaptureSize(for scene: TerminalSessionManagementScene, sceneBounds: CGSize) -> CGSize {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            return sceneBounds
        }
        if scene == .ipadNarrowMultitasking {
            return CGSize(width: 438, height: 834)
        }
        let landscapeWidth = max(sceneBounds.width, sceneBounds.height)
        let landscapeHeight = min(sceneBounds.width, sceneBounds.height)
        return CGSize(width: landscapeWidth, height: landscapeHeight)
    }
    #else
    private static func macCaptureSize(for scene: TerminalSessionManagementScene, isLarge: Bool) -> CGSize {
        switch scene {
        case .macConfirmAndRetry:
            return CGSize(width: 980, height: isLarge ? 960 : 760)
        case .macThisMacSessions, .macRemoteNodeSessions:
            return CGSize(width: 980, height: isLarge ? 760 : 580)
        default:
            return CGSize(width: 980, height: isLarge ? 700 : 600)
        }
    }
    #endif

    private static func encode(_ image: CGImage, name: String) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.invalidImage(name)
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer), data.length > 3_072 else {
            throw Failure.invalidImage(name)
        }
        return data as Data
    }
}

#if os(iOS)
@MainActor
private final class TerminalSessionManagementDisplayCommit {
    private let completion: CheckedContinuation<Void, Never>
    private var framesSeen = 0

    private init(_ completion: CheckedContinuation<Void, Never>) {
        self.completion = completion
    }

    static func wait() async {
        await withCheckedContinuation { completion in
            let target = TerminalSessionManagementDisplayCommit(completion)
            let display = CADisplayLink(target: target, selector: #selector(frame(_:)))
            display.add(to: .main, forMode: .common)
        }
    }

    @objc private func frame(_ display: CADisplayLink) {
        framesSeen += 1
        guard framesSeen >= 3 else { return }
        display.invalidate()
        completion.resume()
    }
}

@main
private struct TerminalSessionManagementSnapshotApp: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task {
                let subdir = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
                let output = URL.documentsDirectory.appendingPathComponent("terminal-session-management-\(subdir)")
                do {
                    try await TerminalSessionManagementSnapshots.export(to: output)
                    try Data().write(to: output.appendingPathComponent("complete"), options: .atomic)
                    exit(EXIT_SUCCESS)
                } catch {
                    let message = "iOS session management snapshot failed: \(error)\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(EXIT_FAILURE)
                }
            }
        }
    }
}
#else
@main
private enum TerminalSessionManagementSnapshotCLI {
    static func main() async throws {
        guard let firstArg = CommandLine.arguments.dropFirst().first else {
            throw CocoaError(.fileNoSuchFile)
        }
        if firstArg == "--verify" {
            try TerminalSessionManagementContractChecks.runAll()
            print("GREEN: TerminalSessionManagementContractChecks passed.")
            return
        }
        try await TerminalSessionManagementSnapshots.export(to: URL(fileURLWithPath: firstArg, isDirectory: true))
    }
}
#endif
