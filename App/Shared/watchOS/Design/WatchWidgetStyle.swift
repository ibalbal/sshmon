import SwiftUI
import SSHMonShared

enum WatchWidgetStyle: String, CaseIterable, Identifiable {
    case resources, trends, network, storage, fleet, attention
    var id: String { rawValue }
    var title: String {
        switch self {
        case .resources: "综合监控"
        case .trends: "资源趋势"
        case .network: "网络监控"
        case .storage: "磁盘监控"
        case .fleet: "多机总览"
        case .attention: "异常优先"
        }
    }
    var subtitle: String {
        switch self {
        case .resources: "三项资源与上下行"
        case .trends: "CPU / 内存曲线与磁盘刻度"
        case .network: "双向速率与三项资源"
        case .storage: "容量优先，保留 CPU 与内存"
        case .fleet: "三台主机，三项资源"
        case .attention: "优先发现断线与高占用"
        }
    }
}
