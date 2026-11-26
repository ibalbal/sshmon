import Foundation
import SSHMonShared

struct WidgetSnapshotCatalog {
    let hosts: [HostSnapshot]
    let message: String?

    static func load() -> WidgetSnapshotCatalog {
        guard let directory = WidgetSnapshotContract.sharedDirectory() else {
            return WidgetSnapshotCatalog(hosts: [], message: "共享容器未配置。请使用同一团队签名并启用 App Group 的 App 与小组件。")
        }
        do {
            return WidgetSnapshotCatalog(hosts: try WidgetSnapshotReader(directory: directory).catalog(), message: nil)
        } catch {
            return WidgetSnapshotCatalog(hosts: [], message: "共享快照暂不可读。请打开主 App 检查共享容器。")
        }
    }
}
