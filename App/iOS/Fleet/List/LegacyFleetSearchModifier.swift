import SwiftUI

/// On iOS 17–25, keeps the navigation-bar drawer `.searchable` on `FleetDashboardView`.
/// On iOS 26+, search lives in the detached Liquid Glass Search Orb (`FleetSearchTabView`).
struct LegacyFleetSearchModifier: ViewModifier {
    @Environment(FleetStore.self) private var fleetStore

    func body(content: Content) -> some View {
        @Bindable var bindableFleet = fleetStore
        if #available(iOS 26.0, *) {
            content
        } else {
            content.searchable(
                text: $bindableFleet.searchQuery,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "搜索主机名、IP 或用户名"
            )
        }
    }
}
