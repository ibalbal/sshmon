import Foundation
import SSHMonCore

struct DemoServerProfile {
    let online: Bool
    let cpu: Double?
    let memory: Double?
    let disk: Double?
    let osSummary: String
    let endpoint: String

    static func resolve(for server: ServerDefinition, demoMaximum: Bool) -> DemoServerProfile? {
        guard server.host == "demo.invalid" else { return nil }
        let scale: (Double) -> Double = { demoMaximum ? 100 : $0 }
        switch server.name {
        case "production-01":
            return DemoServerProfile(online: true, cpu: scale(24), memory: scale(38), disk: scale(62), osSummary: "Ubuntu 24.04", endpoint: "deploy@10.24.0.11:22")
        case "production-02":
            return DemoServerProfile(online: true, cpu: scale(18), memory: scale(44), disk: scale(51), osSummary: "Debian 12", endpoint: "deploy@47.93.118.20:22")
        case "mysql-01":
            return DemoServerProfile(online: true, cpu: scale(89), memory: scale(78), disk: scale(68), osSummary: "Rocky 9.4", endpoint: "dba@10.24.0.30:22")
        case "cache-01":
            return DemoServerProfile(online: true, cpu: scale(6), memory: scale(29), disk: scale(19), osSummary: "Alpine 3.20", endpoint: "redis-prod-host:22")
        case "worker-01":
            return DemoServerProfile(online: false, cpu: nil, memory: nil, disk: nil, osSummary: "Ubuntu 24.04", endpoint: "root@10.88.1.9:22")
        case "staging":
            return DemoServerProfile(online: true, cpu: scale(91), memory: scale(82), disk: scale(74), osSummary: "Ubuntu 22.04", endpoint: "ubuntu@192.168.31.88:22")
        default:
            return DemoServerProfile(online: true, cpu: scale(24), memory: scale(38), disk: scale(62), osSummary: "Ubuntu 24.04", endpoint: "deploy@demo.invalid:22")
        }
    }
}
