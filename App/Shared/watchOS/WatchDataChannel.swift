import Foundation

enum WatchDataChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case iphoneBluetooth
    case cloudServer
    case cached

    var id: String { rawValue }

    var title: String {
        switch self {
        case .iphoneBluetooth: "iPhone 蓝牙直推"
        case .cloudServer: "云端聚合直连"
        case .cached: "本地快照"
        }
    }

    var summaryLabel: String {
        switch self {
        case .iphoneBluetooth: "iPhone 蓝牙同步"
        case .cloudServer: "云端多机聚合"
        case .cached: "本地快照"
        }
    }

    var badgeTitle: String {
        switch self {
        case .iphoneBluetooth: "iPhone 蓝牙"
        case .cloudServer: "云端聚合"
        case .cached: "本地快照"
        }
    }
}
