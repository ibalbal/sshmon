import AppKit
import Foundation

@MainActor
final class ProbeAppDelegate: NSObject, NSApplicationDelegate {
    private let options: ProbeRunOptions
    private var window: NSWindow?
    private var controller: ProbeExperimentController?
    private var activityToken: NSObjectProtocol?

    init(options: ProbeRunOptions) {
        self.options = options
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        let activityOptions: ProcessInfo.ActivityOptions = options.mode == .directColdNewWindow
            ? [.userInitiated, .idleDisplaySleepDisabled]
            : [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical]
        self.activityToken = ProcessInfo.processInfo.beginActivity(
            options: activityOptions,
            reason: "AirTTY P2-04 B1 Metal Latency Probe"
        )

        let width: CGFloat = 960
        let height: CGFloat = 600
        let screen: NSScreen?
        switch options.screenTarget {
        case "builtin":
            screen = NSScreen.screens.first(where: {
                CGDisplayIsBuiltin(ProbeEnvironmentInspector.displayID(for: $0)) != 0
            }) ?? NSScreen.screens.first ?? NSScreen.main
        case "primary":
            screen = NSScreen.screens.first ?? NSScreen.main
        default:
            screen = NSScreen.main ?? NSScreen.screens.first
        }
        let vis = screen?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1280, height: 800)
        let origin = NSPoint(
            x: vis.minX + floor((vis.width - width) * 0.5),
            y: vis.minY + floor((vis.height - height) * 0.5)
        )
        let contentRect = NSRect(origin: origin, size: NSSize(width: width, height: height))

        let win = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.setFrameOrigin(origin)
        win.title = "AirTTY P2-04 Metal Latency Probe (\(options.mode.rawValue))"
        win.level = .normal
        win.isOpaque = true
        win.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        win.colorSpace = .sRGB
        win.isReleasedWhenClosed = false
        self.window = win

        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        // Allow WindowServer + AppKit activation to settle on the live main RunLoop until active & key (bounded).
        func waitForActivation(attempt: Int) {
            guard let win = self.window else { return }
            if !(NSApplication.shared.isActive && win.isKeyWindow) && attempt < 15 {
                NSApplication.shared.activate(ignoringOtherApps: true)
                win.orderFrontRegardless()
                win.makeKeyAndOrderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                    guard self != nil else { return }
                    waitForActivation(attempt: attempt + 1)
                }
                return
            }
            do {
                let renderer = try ProbeMetalRenderer()
                let ctrl = ProbeExperimentController(window: win, renderer: renderer, options: self.options)
                self.controller = ctrl
                ctrl.start {
                    NSApplication.shared.terminate(nil)
                }
            } catch {
                fputs("[probe] FATAL: \(error)\n", stderr)
                NSApplication.shared.terminate(nil)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) {
            waitForActivation(attempt: 0)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        options.mode != .directColdNewWindow
    }
}

func parseCLIOptions() -> ProbeRunOptions {
    var opts = ProbeRunOptions()
    var drawablesExplicit = false
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--mode":
            if i + 1 < args.count, let m = ProbeRunOptions.Mode(rawValue: args[i + 1]) {
                opts.mode = m
            }
            i += 2
        case "--output-dir":
            if i + 1 < args.count { opts.outputDir = args[i + 1] }
            i += 2
        case "--layer":
            if i + 1 < args.count, let l = LayerMode(rawValue: args[i + 1]) {
                opts.layerMode = l
            }
            i += 2
        case "--drawables":
            if i + 1 < args.count, let d = Int(args[i + 1]), d == 2 || d == 3 {
                opts.maxDrawables = d
                drawablesExplicit = true
            }
            i += 2
        case "--latency":
            if i + 1 < args.count, let f = Float(args[i + 1]) {
                opts.preferredLatency = f
            }
            i += 2
        case "--config-filter":
            if i + 1 < args.count { opts.configFilter = args[i + 1] }
            i += 2
        case "--screen":
            if i + 1 < args.count { opts.screenTarget = args[i + 1] }
            i += 2
        case "--samples":
            if i + 1 < args.count, let n = Int(args[i + 1]), n > 0 {
                opts.coldWindowSamples = n
            }
            i += 2
        case "--cold-retry":
            if i + 1 < args.count { opts.coldRetryMode = args[i + 1] }
            i += 2
        default:
            i += 1
        }
    }
    if opts.mode == .directColdNewWindow && !drawablesExplicit {
        opts.maxDrawables = 3
    }
    return opts
}

let cliOpts = parseCLIOptions()
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = ProbeAppDelegate(options: cliOpts)
    app.delegate = delegate
    app.run()
}
