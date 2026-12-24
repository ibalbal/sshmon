import Foundation
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
#if os(macOS)
import AppKit
import XCTest
#elseif os(iOS)
import UIKit
#endif
@testable import SwiftTerm

// MARK: - Standalone Platform Hosts (macOS Foreground .regular Key NSWindow & iOS UIWindow)

#if os(macOS)
@MainActor
private final class DirectMetalBackingView: NSView {
    private let initialMetalLayer: CAMetalLayer
    init(frame: NSRect, metalLayer: CAMetalLayer) {
        self.initialMetalLayer = metalLayer
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func makeBackingLayer() -> CALayer { initialMetalLayer }
}

@MainActor
final class StandaloneMacMetalHost {
    private static var didFinishLaunching = false
    private static var processActivityToken: NSObjectProtocol?

    let window: NSWindow
    let rootView: NSView
    let device: MTLDevice
    let scale: CGFloat
    let layerConfig: TerminalMetalLayerConfiguration
    private(set) var paneViews: [NSView] = []
    private(set) var layers: [CAMetalLayer] = []
    #if DEBUG
    private(set) var debugHUDView: StandaloneDebugHUDOverlayView?
    #endif

    init(
        device: MTLDevice,
        widthPoints: CGFloat = 640,
        heightPoints: CGFloat = 384,
        paneCount: Int = 1,
        origin: CGPoint = CGPoint(x: 60, y: 80),
        layerConfig: TerminalMetalLayerConfiguration = .default
    ) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        if !Self.didFinishLaunching {
            app.finishLaunching()
            Self.didFinishLaunching = true
            Self.processActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled],
                reason: "AirTTY Render Kernel Standalone Host"
            )
        }
        app.activate(ignoringOtherApps: true)
        self.device = device
        self.layerConfig = layerConfig

        let visibleOrigin: CGPoint
        if let screenFrame = NSScreen.main?.visibleFrame {
            visibleOrigin = CGPoint(
                x: min(max(screenFrame.minX + origin.x, screenFrame.minX), max(screenFrame.minX, screenFrame.maxX - widthPoints)),
                y: min(max(screenFrame.minY + origin.y, screenFrame.minY), max(screenFrame.minY, screenFrame.maxY - heightPoints))
            )
        } else {
            visibleOrigin = origin
        }
        let rect = NSRect(x: visibleOrigin.x, y: visibleOrigin.y, width: widthPoints, height: heightPoints)
        let window = NSWindow(
            contentRect: rect, styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.level = .normal
        window.isOpaque = layerConfig.isOpaque
        window.backgroundColor = NSColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
        window.isReleasedWhenClosed = false
        window.title = "AirTTY Render Kernel Standalone Host"

        let backingScale = max(1.0, window.backingScaleFactor)
        let count = max(1, paneCount)
        let bgColor = CGColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)

        let rootView: NSView
        if count == 1 && layerConfig.useDirectBackingLayer {
            let layer = Self.makeConfiguredMetalLayer(
                device: device, frame: NSRect(origin: .zero, size: rect.size),
                scale: backingScale, config: layerConfig, backgroundColor: bgColor
            )
            let directView = DirectMetalBackingView(frame: NSRect(origin: .zero, size: rect.size), metalLayer: layer)
            window.contentView = directView
            layerConfig.apply(to: layer)
            layer.contentsScale = backingScale
            layer.drawableSize = CGSize(width: max(1, rect.width * backingScale), height: max(1, rect.height * backingScale))
            layer.backgroundColor = bgColor
            rootView = directView
            self.window = window
            self.rootView = rootView
            self.scale = backingScale
            self.paneViews = [directView]
            self.layers = [layer]
        } else {
            let containerRoot = NSView(frame: NSRect(origin: .zero, size: rect.size))
            containerRoot.wantsLayer = true
            containerRoot.layer?.contentsScale = backingScale
            containerRoot.layer?.isOpaque = layerConfig.isOpaque
            containerRoot.layer?.backgroundColor = bgColor
            window.contentView = containerRoot
            rootView = containerRoot
            self.window = window
            self.rootView = rootView
            self.scale = backingScale

            let cols = count <= 3 ? count : Int(ceil(sqrt(Double(count))))
            let rows = Int(ceil(Double(count) / Double(cols)))
            let paneWidth = floor(widthPoints / CGFloat(cols))
            let paneHeight = floor(heightPoints / CGFloat(rows))

            for i in 0..<count {
                let c = i % cols
                let r = i / cols
                let paneFrame = NSRect(
                    x: CGFloat(c) * paneWidth,
                    y: CGFloat(rows - 1 - r) * paneHeight,
                    width: paneWidth,
                    height: paneHeight
                )
                let layer = Self.makeConfiguredMetalLayer(
                    device: device, frame: NSRect(origin: .zero, size: paneFrame.size),
                    scale: backingScale, config: layerConfig, backgroundColor: bgColor
                )
                let paneView: NSView
                if layerConfig.useDirectBackingLayer {
                    paneView = DirectMetalBackingView(frame: paneFrame, metalLayer: layer)
                } else {
                    let v = NSView(frame: paneFrame)
                    let container = CALayer()
                    container.frame = CGRect(origin: .zero, size: paneFrame.size)
                    container.contentsScale = backingScale
                    container.isOpaque = layerConfig.isOpaque
                    container.addSublayer(layer)
                    v.layer = container
                    v.wantsLayer = true
                    paneView = v
                }
                rootView.addSubview(paneView)
                if layerConfig.useDirectBackingLayer {
                    layerConfig.apply(to: layer)
                    layer.contentsScale = backingScale
                    layer.drawableSize = CGSize(width: max(1, paneFrame.width * backingScale), height: max(1, paneFrame.height * backingScale))
                    layer.backgroundColor = bgColor
                }
                paneViews.append(paneView)
                layers.append(layer)
            }
        }
        app.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        Self.flushAppKitEvents()
    }

    static func flushAppKitEvents() {
        let app = NSApplication.shared
        while let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
            app.sendEvent(event)
        }
        app.updateWindows()
        CATransaction.flush()
    }

    static func makeConfiguredMetalLayer(
        device: MTLDevice, frame: CGRect, scale: CGFloat,
        config: TerminalMetalLayerConfiguration, backgroundColor: CGColor
    ) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = MetalPipelineSet.preferredColorPixelFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.backgroundColor = backgroundColor
        config.apply(to: layer)
        layer.contentsScale = scale
        layer.frame = frame
        layer.drawableSize = CGSize(width: max(1, frame.width * scale), height: max(1, frame.height * scale))
        return layer
    }

    /// Physical layer swap for mandatory B4 cross-session isolation: old layer immediately loses visibility,
    /// new layer starts with the target session's opaque background color.
    @discardableResult
    func replaceLayer(atPaneIndex index: Int, backgroundColor: CGColor) -> CAMetalLayer {
        precondition(index >= 0 && index < paneViews.count)
        let paneView = paneViews[index]
        let oldLayer = layers[index]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        oldLayer.isHidden = true
        oldLayer.removeFromSuperlayer()
        let newLayer = Self.makeConfiguredMetalLayer(
            device: device, frame: CGRect(origin: .zero, size: paneView.bounds.size),
            scale: scale, config: layerConfig, backgroundColor: backgroundColor
        )
        if layerConfig.useDirectBackingLayer {
            paneView.layer = newLayer
            paneView.wantsLayer = true
        } else {
            paneView.layer?.addSublayer(newLayer)
        }
        layers[index] = newLayer
        CATransaction.commit()
        CATransaction.flush()
        return newLayer
    }

    #if DEBUG
    @discardableResult
    func attachDebugHUD(widthPoints: CGFloat = 540, heightPoints: CGFloat = 220) -> StandaloneDebugHUDOverlayView {
        if let existing = debugHUDView { return existing }
        let hudW = min(widthPoints, max(240, rootView.bounds.width - 24))
        let hudH = min(heightPoints, max(160, rootView.bounds.height - 24))
        let frame = NSRect(x: rootView.bounds.width - hudW - 12, y: rootView.bounds.height - hudH - 12, width: hudW, height: hudH)
        let view = StandaloneDebugHUDOverlayView(frame: frame)
        rootView.addSubview(view)
        debugHUDView = view
        return view
    }
    #endif

    static var isScreenLocked: Bool {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return true }
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let locked = dict["CGSSessionScreenIsLocked"] as? Int, locked == 1 { return true }
        return false
    }

    var isForegroundUnobstructedKeyWindow: Bool {
        NSApplication.shared.isActive && window.isKeyWindow && window.isVisible && window.occlusionState.contains(.visible)
    }

    var foregroundStatusSummary: String {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        return "active=\(NSApplication.shared.isActive) key=\(window.isKeyWindow) visible=\(window.isVisible) occluded=\(!window.occlusionState.contains(.visible)) backingDirect=\(rootView.layer === layers.first) frontmost=\(front)"
    }

    func ensureForegroundKeyWindow() {
        if !isForegroundUnobstructedKeyWindow {
            NSApplication.shared.setActivationPolicy(.regular)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
            Self.flushAppKitEvents()
        }
    }

    func ensureForegroundKeyWindowAsync() async {
        Self.flushAppKitEvents()
        if isForegroundUnobstructedKeyWindow { return }
        let center = NotificationCenter.default
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observers = [
            NSApplication.didBecomeActiveNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didChangeOcclusionStateNotification
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in signal.yield(()) }
        }
        defer {
            observers.forEach { center.removeObserver($0) }
            signal.finish()
        }
        ensureForegroundKeyWindow()
        if isForegroundUnobstructedKeyWindow { return }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch is CancellationError { return }
            signal.finish()
        }
        defer { watchdog.cancel() }
        for await _ in changes {
            if isForegroundUnobstructedKeyWindow { return }
        }
        XCTFail("WindowServer foreground timeout: \(foregroundStatusSummary)")
    }

    var screenMaxRefreshRateHz: Int { window.screen?.maximumFramesPerSecond ?? 60 }

    func resizeWindow(widthPoints: CGFloat, heightPoints: CGFloat) {
        let size = NSSize(width: widthPoints, height: heightPoints)
        window.setContentSize(size)
        rootView.frame = NSRect(origin: .zero, size: size)
        let paneWidth = floor(widthPoints / CGFloat(max(1, paneViews.count)))
        for i in paneViews.indices {
            let paneFrame = NSRect(x: CGFloat(i) * paneWidth, y: 0, width: paneWidth, height: heightPoints)
            paneViews[i].frame = paneFrame
            let localRect = CGRect(origin: .zero, size: paneFrame.size)
            layers[i].frame = localRect
            layers[i].drawableSize = CGSize(width: max(1, paneFrame.width * scale), height: max(1, paneFrame.height * scale))
        }
        Self.flushAppKitEvents()
    }

    func setPaneVisible(_ visible: Bool, at index: Int = 0) {
        guard index >= 0 && index < paneViews.count else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paneViews[index].isHidden = !visible
        layers[index].isHidden = !visible
        CATransaction.commit()
        Self.flushAppKitEvents()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
            window.displayIfNeeded()
        } else {
            window.orderOut(nil)
        }
        Self.flushAppKitEvents()
    }

    func teardown() {
        #if DEBUG
        debugHUDView?.stop()
        debugHUDView?.removeFromSuperview()
        debugHUDView = nil
        #endif
        for layer in layers { layer.removeFromSuperlayer() }
        for pv in paneViews { pv.removeFromSuperview() }
        layers.removeAll()
        paneViews.removeAll()
        window.orderOut(nil)
        window.contentView = nil
    }
}
#elseif os(iOS)
@MainActor
final class StandaloneIOSMetalHost {
    let window: UIWindow
    let rootView: UIView
    let device: MTLDevice
    let scale: CGFloat
    let layerConfig: TerminalMetalLayerConfiguration
    private(set) var layers: [CAMetalLayer] = []

    init(
        device: MTLDevice, widthPoints: CGFloat = 390, heightPoints: CGFloat = 320,
        paneCount: Int = 1, layerConfig: TerminalMetalLayerConfiguration = .default
    ) {
        self.device = device
        self.layerConfig = layerConfig
        let rect = CGRect(x: 0, y: 0, width: widthPoints, height: heightPoints)
        let window = UIWindow(frame: rect)
        let vc = UIViewController()
        vc.view = UIView(frame: rect)
        window.rootViewController = vc
        window.isHidden = false
        window.makeKeyAndVisible()
        self.window = window
        self.rootView = vc.view
        self.scale = 2.0

        let count = max(1, paneCount)
        let paneWidth = floor(widthPoints / CGFloat(count))
        for i in 0..<count {
            let layer = Self.makeLayer(
                device: device, frame: CGRect(x: CGFloat(i) * paneWidth, y: 0, width: paneWidth, height: heightPoints),
                scale: 2.0, config: layerConfig, backgroundColor: CGColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
            )
            rootView.layer.addSublayer(layer)
            layers.append(layer)
        }
    }

    private static func makeLayer(
        device: MTLDevice, frame: CGRect, scale: CGFloat,
        config: TerminalMetalLayerConfiguration, backgroundColor: CGColor
    ) -> CAMetalLayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = MetalPipelineSet.preferredColorPixelFormat
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.backgroundColor = backgroundColor
        config.apply(to: layer)
        layer.contentsScale = scale
        layer.frame = frame
        layer.drawableSize = CGSize(width: max(1, frame.width * scale), height: max(1, frame.height * scale))
        return layer
    }

    @discardableResult
    func replaceLayer(atPaneIndex index: Int, backgroundColor: CGColor) -> CAMetalLayer {
        precondition(index >= 0 && index < layers.count)
        let old = layers[index]
        let frame = old.frame
        old.isHidden = true
        old.removeFromSuperlayer()
        let fresh = Self.makeLayer(device: device, frame: frame, scale: scale, config: layerConfig, backgroundColor: backgroundColor)
        rootView.layer.addSublayer(fresh)
        layers[index] = fresh
        return fresh
    }

    func teardown() {
        for layer in layers { layer.removeFromSuperlayer() }
        layers.removeAll()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
