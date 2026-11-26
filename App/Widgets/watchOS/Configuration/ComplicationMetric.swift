import AppIntents
import Foundation
import SSHMonShared

enum ComplicationMetric: String, AppEnum {
    case cpu, memory, disk
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "指标"
    static let caseDisplayRepresentations: [ComplicationMetric: DisplayRepresentation] = [
        .cpu: "CPU", .memory: "内存", .disk: "磁盘容量"
    ]
    var title: String { switch self { case .cpu: "CPU"; case .memory: "内存"; case .disk: "磁盘" } }
    func value(in host: HostSnapshot?) -> Double? {
        switch self { case .cpu: host?.cpuPercent; case .memory: host?.memoryPercent; case .disk: host?.diskPercent }
    }
}
