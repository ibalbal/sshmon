import SwiftUI
import SSHMonShared

/// Filter mode dropdown menu shown in the regular hosts section header.
struct FleetFilterPickerMenu: View {
    @Environment(FleetStore.self) private var fleetStore

    let onSelect: (FleetFilterMode) -> Void

    var body: some View {
        Menu {
            ForEach(FleetFilterMode.allCases) { mode in
                Button {
                    onSelect(mode)
                } label: {
                    let count = fleetStore.filterCount(for: mode)
                    if fleetStore.filterMode == mode {
                        Label("\(mode.rawValue) (\(count))", systemImage: "checkmark")
                    } else {
                        Text("\(mode.rawValue) (\(count))")
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(fleetStore.filterMode.rawValue)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
            }
            .font(MobileType.captionStrong)
            .foregroundStyle(MobilePalette.accentText)
        }
    }
}
