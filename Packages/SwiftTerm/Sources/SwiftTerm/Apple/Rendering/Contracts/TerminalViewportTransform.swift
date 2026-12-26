import Foundation
import simd

/// Controls whether an overflowing authoritative grid scales down automatically (`autoFit`)
/// or stays at natural `1.0` scale while still computing 2D overflow and pan bounds (`naturalScale`).
/// Explicit `manualViewportScale` (e.g. iOS pinch overview) always takes precedence over this policy.
public enum TerminalViewportScalePolicy: UInt8, Equatable, Hashable, Sendable {
    case autoFit = 0
    case naturalScale = 1
}

/// Uniform viewport scale and 2D pan transform mapping unscaled grid-space points
/// (anchored at `usableContentRectPoints.origin`) into top-down view points.
///
/// Invariants:
/// - `scale` is strictly in `(0, 1.0]`: when the authoritative grid fits inside
///   `usableContentRectPoints`, `scale == 1.0` and `panOffset == .zero` (top-left aligned).
/// - When the authoritative grid exceeds `usableContentRectPoints`, `autoFitScale` shrinks
///   proportionally down to `minViewportScale` (readable font floor), and any remaining overflow
///   becomes 2D-pannable within `[0, maxPanOffset.x] x [0, maxPanOffset.y]`.
/// - When `manualViewportScale` is set (e.g., iOS pinch overview), it overrides `autoFitScale`
///   within `(0, 1.0]`.
public struct TerminalViewportTransform: Equatable, Hashable, Sendable {
    public var scale: Double
    public var panOffset: TerminalPoint
    public var maxPanOffset: TerminalPoint
    public var scaledContentSizePoints: TerminalRect
    public var usableContentRectPoints: TerminalRect

    public init(
        scale: Double = 1.0,
        panOffset: TerminalPoint = .zero,
        maxPanOffset: TerminalPoint = .zero,
        scaledContentSizePoints: TerminalRect = .zero,
        usableContentRectPoints: TerminalRect = .zero
    ) {
        self.scale = min(1.0, max(1e-4, scale.isFinite ? scale : 1.0))
        self.maxPanOffset = TerminalPoint(
            x: max(0, maxPanOffset.x.isFinite ? maxPanOffset.x : 0),
            y: max(0, maxPanOffset.y.isFinite ? maxPanOffset.y : 0)
        )
        self.panOffset = TerminalPoint(
            x: min(self.maxPanOffset.x, max(0, panOffset.x.isFinite ? panOffset.x : 0)),
            y: min(self.maxPanOffset.y, max(0, panOffset.y.isFinite ? panOffset.y : 0))
        )
        self.scaledContentSizePoints = scaledContentSizePoints
        self.usableContentRectPoints = usableContentRectPoints
    }

    public static let identity = TerminalViewportTransform()

    public var isIdentity: Bool {
        abs(scale - 1.0) <= 1e-6 && abs(panOffset.x) <= 1e-6 && abs(panOffset.y) <= 1e-6
    }

    public var isScaled: Bool { scale < 1.0 - 1e-6 }
    public var canPanHorizontally: Bool { maxPanOffset.x > 0.5 }
    public var canPanVertically: Bool { maxPanOffset.y > 0.5 }
    public var canPan: Bool { canPanHorizontally || canPanVertically }

    public static func compute(
        gridCols: Int,
        gridRows: Int,
        cellWidthPoints: Double,
        cellHeightPoints: Double,
        viewportBoundsPoints: TerminalRect,
        contentInsets: TerminalEdgeInsets,
        minViewportScale: Double = 0.0,
        manualViewportScale: Double? = nil,
        requestedPanOffset: TerminalPoint = .zero,
        scalePolicy: TerminalViewportScalePolicy = .autoFit
    ) -> TerminalViewportTransform {
        let usableW = max(0.0, viewportBoundsPoints.width - contentInsets.horizontal)
        let usableH = max(0.0, viewportBoundsPoints.height - contentInsets.vertical)
        let usableRect = TerminalRect(
            x: contentInsets.leading,
            y: contentInsets.top,
            width: usableW,
            height: usableH
        )
        let naturalW = max(0.0, Double(max(1, gridCols)) * max(1e-4, cellWidthPoints))
        let naturalH = max(0.0, Double(max(1, gridRows)) * max(1e-4, cellHeightPoints))
        guard usableW > 1e-4, usableH > 1e-4, naturalW > 1e-4, naturalH > 1e-4 else {
            return TerminalViewportTransform(
                scale: 1.0,
                panOffset: .zero,
                maxPanOffset: .zero,
                scaledContentSizePoints: TerminalRect(x: usableRect.x, y: usableRect.y, width: naturalW, height: naturalH),
                usableContentRectPoints: usableRect
            )
        }

        let fitScale = min(1.0, min(usableW / naturalW, usableH / naturalH))
        let clampedMin = (minViewportScale.isFinite && minViewportScale > 0)
            ? min(1.0, max(1e-4, minViewportScale))
            : 0.0
        let autoFitScale = clampedMin > 0 ? min(1.0, max(clampedMin, fitScale)) : fitScale
        let rawEffective: Double
        if let manual = manualViewportScale, manual.isFinite, manual > 0 {
            rawEffective = min(1.0, max(1e-4, manual))
        } else {
            switch scalePolicy {
            case .autoFit:
                rawEffective = autoFitScale
            case .naturalScale:
                rawEffective = 1.0
            }
        }
        let effectiveScale = abs(rawEffective - 1.0) <= 1e-6 ? 1.0 : rawEffective

        let scaledW = naturalW * effectiveScale
        let scaledH = naturalH * effectiveScale
        let maxPanX = max(0.0, scaledW - usableW)
        let maxPanY = max(0.0, scaledH - usableH)
        let reqX = requestedPanOffset.x.isFinite ? requestedPanOffset.x : 0.0
        let reqY = requestedPanOffset.y.isFinite ? requestedPanOffset.y : 0.0
        let clampedPan = TerminalPoint(
            x: min(maxPanX, max(0.0, reqX)),
            y: min(maxPanY, max(0.0, reqY))
        )
        return TerminalViewportTransform(
            scale: effectiveScale,
            panOffset: clampedPan,
            maxPanOffset: TerminalPoint(x: maxPanX, y: maxPanY),
            scaledContentSizePoints: TerminalRect(
                x: usableRect.x - clampedPan.x,
                y: usableRect.y - clampedPan.y,
                width: scaledW,
                height: scaledH
            ),
            usableContentRectPoints: usableRect
        )
    }

    /// Maps an unscaled grid-space top-down point to view-space top-down points.
    public func gridToView(_ point: TerminalPoint) -> TerminalPoint {
        if isIdentity { return point }
        let ax = usableContentRectPoints.x
        let ay = usableContentRectPoints.y
        return TerminalPoint(
            x: ax + (point.x - ax) * scale - panOffset.x,
            y: ay + (point.y - ay) * scale - panOffset.y
        )
    }

    /// Maps a view-space top-down point back into unscaled grid-space top-down points.
    public func viewToGrid(_ point: TerminalPoint) -> TerminalPoint {
        if isIdentity { return point }
        let ax = usableContentRectPoints.x
        let ay = usableContentRectPoints.y
        let invScale = 1.0 / max(1e-4, scale)
        return TerminalPoint(
            x: ax + (point.x - ax + panOffset.x) * invScale,
            y: ay + (point.y - ay + panOffset.y) * invScale
        )
    }

    /// Maps an unscaled grid-space top-down rect to view-space top-down points.
    public func gridToView(_ rect: TerminalRect) -> TerminalRect {
        if isIdentity { return rect }
        let origin = gridToView(TerminalPoint(x: rect.x, y: rect.y))
        return TerminalRect(
            x: origin.x,
            y: origin.y,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    /// Maps a view-space top-down rect back into unscaled grid-space top-down points.
    public func viewToGrid(_ rect: TerminalRect) -> TerminalRect {
        if isIdentity { return rect }
        let origin = viewToGrid(TerminalPoint(x: rect.x, y: rect.y))
        let invScale = 1.0 / max(1e-4, scale)
        return TerminalRect(
            x: origin.x,
            y: origin.y,
            width: rect.width * invScale,
            height: rect.height * invScale
        )
    }

    /// Computes bottom-left Metal pixel translation for `pos_screen = pos_grid * scale + translate`.
    public func metalViewportTranslate(drawableHeightPixels: Float, backingScale: Double) -> SIMD2<Float> {
        if isIdentity { return .zero }
        let s = Float(scale)
        let bs = Float(max(1.0, backingScale))
        let anchorX = Float(usableContentRectPoints.x) * bs
        let anchorY = drawableHeightPixels - Float(usableContentRectPoints.y) * bs
        let panXPx = Float(panOffset.x) * bs
        let panYPx = Float(panOffset.y) * bs
        return SIMD2<Float>(
            anchorX * (1.0 - s) - panXPx,
            anchorY * (1.0 - s) + panYPx
        )
    }
}
