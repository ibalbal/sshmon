import Foundation

struct HistoryChartPoint: Sendable {
    let date: Date
    let sessionID: UUID?
    let cpu: Double?
    let memory: Double?
}
