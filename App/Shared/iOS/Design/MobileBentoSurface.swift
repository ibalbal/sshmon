import SwiftUI

/// Pure Apple-native zero-border content card (solid graphite surface in Dark, crisp soft-shadow Porcelain in Light).
public struct MobileBentoSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    public var shape: S
    public var fillColor: Color
    public var borderColor: Color?

    public init(shape: S, fillColor: Color = MobilePalette.surface, borderColor: Color? = nil) {
        self.shape = shape
        self.fillColor = fillColor
        self.borderColor = borderColor
    }

    public func body(content: Content) -> some View {
        let increased = colorSchemeContrast == .increased
        content
            .background(fillColor, in: shape)
            .overlay {
                if let borderColor {
                    shape.strokeBorder(borderColor, lineWidth: increased ? 1.25 : 0.75)
                } else if increased {
                    shape.strokeBorder(MobilePalette.strongLine, lineWidth: 1.0)
                } else {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [MobilePalette.cardHighlight, Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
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
