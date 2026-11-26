import SSHMonCore
import SwiftUI
import SSHMonShared

/// Placeholder skeleton section shown while the initial cloud poll is in flight.
struct FleetSkeletonSection: View {
    var body: some View {
        Section {
            ForEach(0..<4, id: \.self) { index in
                FleetHostRow(
                    host: HostSnapshot(
                        hostID: UUID(),
                        name: "prod-node-0\(index + 1)",
                        status: .connected,
                        sampledAt: Date(),
                        cpuPercent: 42,
                        memoryPercent: 60,
                        diskPercent: 50
                    ),
                    health: .normal,
                    endpointLabel: "10.0.0.1\(index)"
                )
                .redacted(reason: .placeholder)
                .skeletonBreathing()
                .listRowBackground(MobilePalette.surface)
                .listRowInsets(EdgeInsets())
            }
        } header: {
            Text("正在同步节点")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.secondary)
                .textCase(nil)
        }
    }
}
