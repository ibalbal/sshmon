import AppKit

enum MonitorScreenGeometry {
    static var visibleFrames: [CGRect] {
        let frames = NSScreen.screens.map(\.visibleFrame)
        return frames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 875)] : frames
    }

    @MainActor
    static func visibleFrame(for window: NSWindow) -> CGRect {
        window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? visibleFrames[0]
    }
}
