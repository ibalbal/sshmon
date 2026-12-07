import SSHMonCore
import SwiftUI

/// Horizontally scrollable SFTP path breadcrumb bar with Apple HIG `44pt` touch targets
/// and declarative `.selection` haptic feedback (extracted from `MobileSFTPBrowserSheet`).
struct MobileSFTPBreadcrumbBar: View {
    let currentPath: String
    let onNavigate: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                let crumbs = SFTPPath.breadcrumbs(for: currentPath)
                ForEach(Array(crumbs.enumerated()), id: \.element.path) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .imageScale(.small)
                            .font(MobileType.monoMicro)
                            .foregroundStyle(MobilePalette.muted)
                            .accessibilityHidden(true)
                    }
                    Button {
                        onNavigate(crumb.path)
                    } label: {
                        Text(crumb.title)
                            .font(idx == crumbs.count - 1 ? MobileType.monoCaptionStrong : MobileType.monoCaption)
                            .foregroundStyle(idx == crumbs.count - 1 ? MobilePalette.text : MobilePalette.accentText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(crumb.path)
                }
            }
            .padding(.horizontal, 12)
        }
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
        .sensoryFeedback(.selection, trigger: currentPath)
    }
}
