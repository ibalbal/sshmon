import SwiftUI

struct DockTableHeader: View {
    let columns: DockTableColumns
    let showsSelection: Bool

    var body: some View {
        HStack(spacing: columns.gap) {
            Text("服务器").frame(maxWidth: .infinity, alignment: .leading)
            Text("网络").frame(width: columns.network, alignment: .leading)
            Text("资源").frame(width: columns.resources, alignment: .trailing)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(MonitorColor.secondary)
        .padding(.leading, showsSelection ? 24 : 11)
        .padding(.trailing, 12)
    }
}
