import Foundation

struct MetricPoint: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    let value: Double?
}
