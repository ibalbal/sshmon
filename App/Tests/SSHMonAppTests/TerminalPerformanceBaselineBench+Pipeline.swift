import AppKit
import Foundation
import Observation
import QuartzCore
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
import SSHMonShared
@testable import SwiftTerm

/// Keeps one `MacWindowRenderHost` alive for a bench window and asks the render thread for a
/// 120 Hz cadence. The host still owns the thread, the Metal renderer, and the display link.
@MainActor
final class BenchWindowRenderBridge: NSObject, NSWindowDelegate, MacWindowRenderThreadProviding {
    static let requestedCadenceHz = 120

    private let host: MacWindowRenderHost

    init(window: NSWindow, label: String) {
        host = MacWindowRenderHost(window: window, label: label)
        super.init()
        window.delegate = self
    }

    var windowRenderThread: TerminalWindowRenderThread? { host.windowRenderThread }

    /// The product host reports the panel rate. This bench asks for 120 Hz, which is the
    /// Phase 0 timer cadence, and records whatever the display link actually delivers.
    var displayMaxRefreshRateHz: Int { Self.requestedCadenceHz }

    func refreshDisplayCadence(for view: NSView) {
        host.refreshDisplayCadence(for: view)
        guard let pane = view as? MacTerminalSurfaceView else { return }
        var policy = pane.surfacePolicy
        policy.displayMaxRefreshRateHz = Self.requestedCadenceHz
        pane.updateSurfacePolicy(policy)
    }

    func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        host.captureOffscreen(surface: surface, completion: completion)
    }

    func invalidate() {
        host.invalidate()
    }
}

/// Counts Observation invalidations of the same `core.state` reads a tab chip performs.
@MainActor
final class ChipInvalidationCounter {
    private(set) var invalidations = 0
    private var read: (() -> Void)?

    func start(_ read: @escaping () -> Void) {
        self.read = read
        arm()
    }

    func stop() {
        read = nil
    }

    private func arm() {
        guard let read else { return }
        withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.read != nil else { return }
                self.invalidations += 1
                self.arm()
            }
        }
    }
}

struct RenderFrameBench: Codable {
    let presentedFrames: Int
    let presentedAvgFPS: Double
    let presentedWorst1sFPS: Double
    let completedFrames: Int
    let completedAvgFPS: Double
    let droppedFrames: Int
    let nonScreenCompletedFrames: Int
    let measuredCadenceHz: Double
    let maxPresentedIntervalMs: Double
    let displayLinkWakeups: Int
    let policyHz: Int
    let renderThreadAttached: Bool
}

struct BenchPipeline: Codable {
    let dataRoot: String
    let controlSocketPath: String
    let isolatedUnderTmp: Bool
    let netdCommands: [String]
    let surfaceType: String
    let frameCounter: String
    let screenMaximumFramesPerSecond: Int
    let requestedCadenceHz: Int
    let lowPowerMode: Bool
}

extension TerminalPerformanceBaselineBench {
    /// XCTest returns before `applicationDidFinishLaunching` starts netd.
    /// This uses the same controller the App uses, on the isolated data root.
    @MainActor
    func startBenchNetd() async throws -> MeshDaemonController {
        let root = AirTTYDataRoot.process
        let controller = MeshDaemonController(isDemo: false, dataRoot: root.paths, defaults: root.defaults)
        let started = await controller.ensureDaemonRunningIfNeeded(silent: false)
        guard started else {
            let binary = SSHAppSupport.netdURL()?.path ?? "missing"
            throw NSError(
                domain: "AirTTYBench",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey:
                    "netd did not start (\(controller.daemonLifecycleFeedback?.message ?? "")); binary=\(binary); socket=\(controller.controlSocketPath)"]
            )
        }
        addTeardownBlock { @MainActor in
            await controller.shutdown(stopBackgroundDaemon: true)
        }
        return controller
    }

    @MainActor
    func installRenderBridge(on window: NSWindow, label: String) -> BenchWindowRenderBridge {
        let bridge = BenchWindowRenderBridge(window: window, label: label)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return bridge
    }

    @MainActor
    func waitUntilRenderThreadAttached(_ surface: MacTerminalSurfaceView) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while surface.attachedWindowRenderThread == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return surface.attachedWindowRenderThread != nil
    }

    /// `sshmon-netd` processes whose arguments name this run's state directory.
    /// The pipe is drained before `waitUntilExit`; the other order fills the
    /// pipe and blocks both `ps` and this caller.
    func netdCommands(stateDirectory: String) -> [String] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "command="]
        let pipe = Pipe()
        task.standardOutput = pipe
        do {
            try task.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        let needles = Self.netdStateNeedles(stateDirectory)
        return text.split(separator: "\n").map(String.init).filter { line in
            line.contains("sshmon-netd") && needles.contains { line.contains($0) }
        }
    }

    nonisolated static func netdStateNeedles(_ path: String) -> [String] {
        if path.hasPrefix("/private/tmp/") {
            return [path, "/tmp/" + path.dropFirst("/private".count)]
        }
        if path.hasPrefix("/tmp/") {
            return [path, "/private" + path]
        }
        return [path]
    }

    @MainActor
    func makePipelineProof() -> BenchPipeline {
        let paths = AirTTYDataPaths.current()
        let root = paths.directory.resolvingSymlinksInPath().path
        let isolated = root.hasPrefix("/tmp/") || root.hasPrefix("/private/tmp/")
        return BenchPipeline(
            dataRoot: root,
            controlSocketPath: paths.controlSocketPath,
            isolatedUnderTmp: isolated,
            netdCommands: netdCommands(stateDirectory: paths.stateDirectory.path),
            surfaceType: "MacTerminalSurfaceView",
            frameCounter: "TerminalRenderDiagnostics.presentedFrames (MTLDrawable.presentedTime)",
            screenMaximumFramesPerSecond: NSScreen.main?.maximumFramesPerSecond ?? 0,
            requestedCadenceHz: BenchWindowRenderBridge.requestedCadenceHz,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    /// Reads the properties `TerminalTabChip` reaches through `tabActivitySubtitle`.
    @MainActor
    func armChipCounter(for session: ManagedBenchSession) -> (ChipInvalidationCounter, String) {
        let counter = ChipInvalidationCounter()
        if let ssh = session.sshSession {
            counter.start { _ = ssh.tabActivitySubtitle }
            return (counter, "SSHTerminalSession.tabActivitySubtitle")
        }
        if let core = session.core {
            counter.start {
                _ = core.state.controllerDeviceName
                _ = core.state.isHistoryOnly
                _ = core.isHistoryOnly
                if case .attached = core.state.link {}
            }
            return (counter, "core.state controllerDeviceName/isHistoryOnly/link")
        }
        return (counter, "no core")
    }
}

/// Samples render-thread presentation counters. The diagnostics reset at the start of the window.
@MainActor
final class RenderFrameSampler {
    private let surface: MacTerminalSurfaceView
    private var samples: [(time: CFTimeInterval, presented: Int, completed: Int)] = []

    init(surface: MacTerminalSurfaceView) {
        self.surface = surface
        surface.renderSurface.diagnostics.reset()
        record()
    }

    func record() {
        let snap = surface.renderDiagnostics
        samples.append((CACurrentMediaTime(), Int(snap.presentedFrames), Int(snap.gpuCompletedFrames)))
    }

    func finish(duration: Double) -> RenderFrameBench {
        record()
        let report = surface.renderSurface.diagnostics.report()
        let snap = report.snapshot
        let presented = Int(snap.presentedFrames)
        let completed = Int(snap.gpuCompletedFrames)
        let span = max(0.001, duration)
        let maxIntervalMs = Double(report.effectivePresentedIntervalStats.maxNanoseconds) / 1_000_000.0
        return RenderFrameBench(
            presentedFrames: presented,
            presentedAvgFPS: Double(presented) / span,
            presentedWorst1sFPS: Self.worstOneSecondFPS(samples.map { ($0.time, $0.presented) }),
            completedFrames: completed,
            completedAvgFPS: Double(completed) / span,
            droppedFrames: Int(snap.droppedFrames),
            nonScreenCompletedFrames: Int(snap.nonScreenCompletedFrames),
            measuredCadenceHz: report.measuredDisplayCadenceHz,
            maxPresentedIntervalMs: maxIntervalMs,
            displayLinkWakeups: Int(snap.displayLinkWakeups),
            policyHz: surface.surfacePolicy.displayMaxRefreshRateHz,
            renderThreadAttached: surface.attachedWindowRenderThread != nil
        )
    }

    /// Lowest frame count over any window of at least one second.
    private static func worstOneSecondFPS(_ samples: [(CFTimeInterval, Int)]) -> Double {
        guard let first = samples.first, let last = samples.last, samples.count >= 2 else { return 0 }
        var worst = Double.greatestFiniteMagnitude
        var start = 0
        for end in samples.indices where end > start {
            while start < end, samples[end].0 - samples[start].0 >= 1 {
                let frames = samples[end].1 - samples[start].1
                let dt = samples[end].0 - samples[start].0
                if dt > 0 { worst = min(worst, Double(frames) / dt) }
                start += 1
            }
        }
        if worst == .greatestFiniteMagnitude {
            return Double(last.1 - first.1) / max(0.001, last.0 - first.0)
        }
        return worst
    }
}
