import SwiftUI

// MARK: - Atmospheric Canvas

public struct MobileAmbientCanvas: View {
    @Environment(\.colorScheme) private var colorScheme
    public var ambientTint: Color?

    public init(ambientTint: Color? = nil) {
        self.ambientTint = ambientTint
    }

    public var body: some View {
        ZStack(alignment: .top) {
            MobilePalette.background.ignoresSafeArea()
            if let ambientTint {
                RadialGradient(
                    colors: [
                        ambientTint.opacity(colorScheme == .dark ? 0.11 : 0.08),
                        Color.clear,
                    ],
                    center: .top,
                    startRadius: 8,
                    endRadius: 280
                )
                .frame(height: 300)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
    }
}
