import SwiftUI

enum FleetServerTable {
    static let sidePadding: CGFloat = 12
    static let spacing: CGFloat = 10
    static let statusWidth: CGFloat = 92
    static let cpuWidth: CGFloat = 43
    static let memoryWidth: CGFloat = 53
    static let actionsWidth: CGFloat = 120
}

struct FleetServerTableHeader: View {
    var body: some View {
        HStack(spacing: FleetServerTable.spacing) {
            Text("主机").frame(maxWidth: .infinity, alignment: .leading)
            Text("连接状态").frame(width: FleetServerTable.statusWidth, alignment: .leading)
            Text("CPU").frame(width: FleetServerTable.cpuWidth, alignment: .trailing)
            Text("内存").frame(width: FleetServerTable.memoryWidth, alignment: .trailing)
            Text("操作").frame(width: FleetServerTable.actionsWidth, alignment: .trailing)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(MonitorColor.secondary)
        .padding(.horizontal, FleetServerTable.sidePadding)
        .frame(height: 34)
        .background(SettingsPalette.inspector)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityAddTraits(.isHeader)
    }
}
