import SwiftUI

// MARK: - Specular Bento Glass Surface

public struct MobileGlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    public var cornerRadius: CGFloat
    public var tintGlow: Color?
    public var padding: CGFloat
    @ViewBuilder public let content: () -> Content

    public init(
        cornerRadius: CGFloat = 18,
        tintGlow: Color? = nil,
        padding: CGFloat = 14,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.cornerRadius = cornerRadius
        self.tintGlow = tintGlow
        self.padding = padding
        self.content = content
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content()
            .padding(padding)
            .background {
                ZStack {
                    LinearGradient(
                        colors: [MobilePalette.cardTop, MobilePalette.cardBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    if let tintGlow {
                        LinearGradient(
                            colors: [
                                tintGlow.opacity(colorScheme == .dark ? 0.13 : 0.09),
                                Color.clear,
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: borderColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            }
            .shadow(
                color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.045),
                radius: colorScheme == .dark ? 10 : 8,
                x: 0,
                y: colorScheme == .dark ? 4 : 3
            )
    }

    private var borderColors: [Color] {
        if let tintGlow {
            return [
                tintGlow.opacity(colorScheme == .dark ? 0.45 : 0.38),
                tintGlow.opacity(colorScheme == .dark ? 0.14 : 0.12),
            ]
        }
        if colorScheme == .dark {
            return [Color.white.opacity(0.14), Color.white.opacity(0.04)]
        } else {
            return [Color.black.opacity(0.075), Color.black.opacity(0.04)]
        }
    }
}
