import SwiftUI

/// Pure Apple-native zero-border content card (solid graphite surface in Dark, crisp soft-shadow Porcelain in Light).
public struct MobileBentoSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var shape: S
    public var fillColor: Color
    public var borderColor: Color?

    public init(shape: S, fillColor: Color = MobilePalette.surface, borderColor: Color? = nil) {
        self.shape = shape
        self.fillColor = fillColor
        self.borderColor = borderColor
    }

    public func body(content: Content) -> some View {
        content
            .background(fillColor, in: shape)
            .overlay {
                if let borderColor {
                    shape.strokeBorder(borderColor, lineWidth: 0.75)
                }
            }
            .shadow(
                color: colorScheme == .dark ? Color.clear : Color.black.opacity(0.038),
                radius: 8,
                x: 0,
                y: 2
            )
    }
}

public extension View {
    func serverCard(
        cornerRadius: CGFloat = MobileMetrics.groupCornerRadius,
        fill: Color = MobilePalette.surface,
        border: Color? = nil
    ) -> some View {
        modifier(MobileBentoSurface(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            fillColor: fill,
            borderColor: border
        ))
    }

    func bentoCard(
        cornerRadius: CGFloat = MobileMetrics.groupCornerRadius,
        fill: Color = MobilePalette.surface,
        border: Color? = nil
    ) -> some View {
        serverCard(cornerRadius: cornerRadius, fill: fill, border: border)
    }
}
