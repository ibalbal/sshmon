import AppKit
import CoreGraphics
import Foundation
import Metal
import QuartzCore

struct OverlappingWindowInfo: Codable {
    let windowNumber: Int
    let ownerName: String
    let title: String
    let layer: Int
    let alpha: Double
    let bounds: String
}

struct VerifiedLayerSettings: Codable {
    let configID: String
    let layerMode: String
    let viewLayerIsMetalLayer: Bool
    let layerChain: [String]
    let pixelFormat: String
    let colorSpaceName: String
    let isOpaque: Bool
    let backgroundColorOpaque: Bool
    let wantsExtendedDynamicRangeContent: Bool
    let framebufferOnly: Bool
    let displaySyncEnabled: Bool
    let presentsWithTransaction: Bool
    let allowsNextDrawableTimeout: Bool
    let maximumDrawableCount: Int
    let contentsScale: Double
    let drawableWidth: Int
    let drawableHeight: Int
    let preferredFrameLatency: Float
    let preferredFrameRateMin: Float
    let preferredFrameRateMax: Float
    let preferredFrameRatePref: Float
}

struct WindowVerificationSnapshot: Codable {
    let timestampS: Double
    let activationPolicyRaw: Int
    let activationPolicyName: String
    let appIsActive: Bool
    let windowNumber: Int
    let windowLevel: Int
    let windowIsKey: Bool
    let windowIsMain: Bool
    let windowIsVisible: Bool
    let windowIsOpaque: Bool
    let occlusionStateVisible: Bool
    let screenIsAsleep: Bool
    let screenIsLocked: Bool
    let windowFrame: String
    let screenVisibleFrame: String
    let overlappingNormalWindows: [OverlappingWindowInfo]
    let isUnobstructed: Bool
}

struct DisplayInfoSnapshot: Codable {
    let localizedName: String
    let displayID: UInt32
    let maximumFramesPerSecond: Int
    let nominalPeriodMs: Double
    let cgModeRefreshRateHz: Double
    let cgModePixelWidth: Int
    let cgModePixelHeight: Int
    let backingScaleFactor: Double
    let colorSpaceName: String
    let maxEDRComponentValue: Double
    let frame: String
    let visibleFrame: String
    let supportsAbove60HzModes: Bool
    let availableRefreshRatesHz: [Double]
}

struct ProbeEnvironmentReport: Codable {
    let capturedAtISO8601: String
    let osVersion: String
    let hostName: String
    let bundleIdentifier: String
    let executablePath: String
    let metalDeviceName: String
    let metalHasUnifiedMemory: Bool
    let metalRecommendedMaxWorkingSetMiB: Double
    let display: DisplayInfoSnapshot
    let initialWindowVerification: WindowVerificationSnapshot
    var configLayerSettings: [VerifiedLayerSettings] = []
    var perConfigWindowChecks: [String: WindowVerificationSnapshot] = [:]
}

@MainActor
enum ProbeEnvironmentInspector {
    static func isScreenLocked() -> Bool {
        let mainID = CGMainDisplayID()
        if CGDisplayIsAsleep(mainID) != 0 {
            return true
        }
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let locked = dict["CGSSessionScreenIsLocked"] as? Int,
           locked == 1 {
            return true
        }
        return false
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(num.uint32Value)
        }
        return CGMainDisplayID()
    }

    static func inspectDisplay(for window: NSWindow) -> DisplayInfoSnapshot {
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        let id = screen.map { displayID(for: $0) } ?? CGMainDisplayID()
        let maxFPS = screen?.maximumFramesPerSecond ?? 60
        let mode = CGDisplayCopyDisplayMode(id)
        let cgRefresh = mode?.refreshRate ?? 0.0
        let pixelW = mode?.pixelWidth ?? Int((screen?.frame.width ?? 0) * (screen?.backingScaleFactor ?? 1))
        let pixelH = mode?.pixelHeight ?? Int((screen?.frame.height ?? 0) * (screen?.backingScaleFactor ?? 1))

        var rates = Set<Double>()
        if let allModes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] {
            for m in allModes where m.refreshRate > 0 {
                rates.insert((m.refreshRate * 100.0).rounded() / 100.0)
            }
        }
        let sortedRates = rates.sorted()
        let supportsAbove60 = sortedRates.contains { $0 > 61.0 } || maxFPS > 60

        return DisplayInfoSnapshot(
            localizedName: screen?.localizedName ?? "Unknown",
            displayID: id,
            maximumFramesPerSecond: maxFPS,
            nominalPeriodMs: 1000.0 / Double(max(1, maxFPS)),
            cgModeRefreshRateHz: cgRefresh,
            cgModePixelWidth: pixelW,
            cgModePixelHeight: pixelH,
            backingScaleFactor: Double(screen?.backingScaleFactor ?? window.backingScaleFactor),
            colorSpaceName: screen?.colorSpace?.localizedName ?? "Unknown",
            maxEDRComponentValue: Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0),
            frame: NSStringFromRect(screen?.frame ?? .zero),
            visibleFrame: NSStringFromRect(screen?.visibleFrame ?? .zero),
            supportsAbove60HzModes: supportsAbove60,
            availableRefreshRatesHz: sortedRates
        )
    }

    static func inspectWindow(_ window: NSWindow) -> WindowVerificationSnapshot {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        let policyName: String
        switch policy {
        case .regular: policyName = "regular"
        case .accessory: policyName = "accessory"
        case .prohibited: policyName = "prohibited"
        @unknown default: policyName = "unknown(\(policy.rawValue))"
        }

        let screen = window.screen ?? NSScreen.main
        let dispID = screen.map { displayID(for: $0) } ?? CGMainDisplayID()
        let screenAsleep = CGDisplayIsAsleep(dispID) != 0
        let screenLocked = isScreenLocked()

        // Convert Cocoa bottom-left window frame to CG top-left display coordinates for overlap check.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen?.frame.height ?? 0
        let wf = window.frame
        let cgWinRect = CGRect(
            x: wf.origin.x,
            y: primaryHeight - (wf.origin.y + wf.size.height),
            width: wf.size.width,
            height: wf.size.height
        )

        var overlaps: [OverlappingWindowInfo] = []
        let myWinID = CGWindowID(window.windowNumber)
        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements], myWinID) as? [[String: Any]] {
            for entry in infoList {
                let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
                let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
                let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
                let title = (entry[kCGWindowName as String] as? String) ?? ""
                let num = (entry[kCGWindowNumber as String] as? Int) ?? 0
                guard alpha > 0.01 else { continue }
                guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                      let otherRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                    continue
                }
                // Normal user windows (0), floating (3), modal (8), utility (19); exclude Dock/MenuBar system chrome (>= 20).
                if otherRect.intersects(cgWinRect) && layer >= 0 && layer < 20 {
                    overlaps.append(
                        OverlappingWindowInfo(
                            windowNumber: num,
                            ownerName: owner,
                            title: title,
                            layer: layer,
                            alpha: alpha,
                            bounds: NSStringFromRect(otherRect)
                        )
                    )
                }
            }
        }

        let occluded = !window.occlusionState.contains(.visible)
        return WindowVerificationSnapshot(
            timestampS: CACurrentMediaTime(),
            activationPolicyRaw: policy.rawValue,
            activationPolicyName: policyName,
            appIsActive: app.isActive,
            windowNumber: window.windowNumber,
            windowLevel: window.level.rawValue,
            windowIsKey: window.isKeyWindow,
            windowIsMain: window.isMainWindow,
            windowIsVisible: window.isVisible,
            windowIsOpaque: window.isOpaque,
            occlusionStateVisible: !occluded,
            screenIsAsleep: screenAsleep,
            screenIsLocked: screenLocked,
            windowFrame: NSStringFromRect(window.frame),
            screenVisibleFrame: NSStringFromRect(screen?.visibleFrame ?? .zero),
            overlappingNormalWindows: overlaps,
            isUnobstructed: !occluded && window.isVisible && overlaps.isEmpty && !screenLocked && !screenAsleep
        )
    }

    static func inspectLayer(
        config: ProbeConfiguration,
        contentView: NSView,
        metalLayer: CAMetalLayer,
        displayLink: CAMetalDisplayLink?
    ) -> VerifiedLayerSettings {
        var chain: [String] = []
        var cursor: CALayer? = metalLayer
        while let current = cursor {
            chain.append(String(describing: type(of: current)))
            cursor = current.superlayer
        }
        let bgAlpha = metalLayer.backgroundColor?.alpha ?? 0.0
        let range = displayLink?.preferredFrameRateRange ?? CAFrameRateRange(minimum: 0, maximum: 0, preferred: 0)
        return VerifiedLayerSettings(
            configID: config.id,
            layerMode: config.layerMode.rawValue,
            viewLayerIsMetalLayer: contentView.layer === metalLayer,
            layerChain: chain,
            pixelFormat: pixelFormatName(metalLayer.pixelFormat),
            colorSpaceName: (metalLayer.colorspace?.name as String?) ?? "nil",
            isOpaque: metalLayer.isOpaque,
            backgroundColorOpaque: bgAlpha >= 0.999,
            wantsExtendedDynamicRangeContent: metalLayer.wantsExtendedDynamicRangeContent,
            framebufferOnly: metalLayer.framebufferOnly,
            displaySyncEnabled: metalLayer.displaySyncEnabled,
            presentsWithTransaction: metalLayer.presentsWithTransaction,
            allowsNextDrawableTimeout: metalLayer.allowsNextDrawableTimeout,
            maximumDrawableCount: metalLayer.maximumDrawableCount,
            contentsScale: Double(metalLayer.contentsScale),
            drawableWidth: Int(metalLayer.drawableSize.width),
            drawableHeight: Int(metalLayer.drawableSize.height),
            preferredFrameLatency: displayLink?.preferredFrameLatency ?? 0,
            preferredFrameRateMin: range.minimum,
            preferredFrameRateMax: range.maximum,
            preferredFrameRatePref: range.preferred ?? 0
        )
    }

    static func pixelFormatName(_ format: MTLPixelFormat) -> String {
        switch format {
        case .bgra8Unorm_srgb: return "bgra8Unorm_srgb"
        case .bgra8Unorm: return "bgra8Unorm"
        case .rgba16Float: return "rgba16Float"
        default: return "MTLPixelFormat(\(format.rawValue))"
        }
    }
}
