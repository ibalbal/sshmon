import Foundation

enum HistoryPeriod: String, CaseIterable, Sendable {
    case hour = "1 小时"
    case day = "24 小时"

    var duration: TimeInterval { self == .hour ? 3600 : 86400 }
}
