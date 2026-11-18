import AppKit
import SwiftUI
import ServerMonitorShared

@main
struct RenderWatch {
    @MainActor static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/watch-design-preview", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_120)
        let sample = now.addingTimeInterval(-120)
        func host(_ index: Int, maximum: Bool = false) -> HostSnapshot {
            let cpu = maximum ? 100.0 : [23.0, 13, 94][index]
            return HostSnapshot(hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: maximum ? "production-eu-west-very-long-hostname" : ["production-01", "mysql-01", "worker-01"][index],
                status: .connected, sampledAt: sample, cpuPercent: cpu, memoryPercent: maximum ? 100 : [62, 79, 42][index],
                receiveBytesPerSecond: maximum ? 999_000_000_000 : 2_400_000, sendBytesPerSecond: maximum ? 100_000_000_000 : 186_000,
                diskPercent: maximum ? 100 : [48, 65, 76][index],
                cpuHistory: (0..<30).map { SnapshotPoint(sampledAt: sample.addingTimeInterval(Double($0 - 29) * 2), value: min(100, max(0, cpu + sin(Double($0) * 0.7) * 7))) },
                memoryHistory: (0..<30).map { SnapshotPoint(sampledAt: sample.addingTimeInterval(Double($0 - 29) * 2), value: [62.0, 79, 42][index] + sin(Double($0) * 0.2) * 2) })
        }
        let hosts = (0..<3).map { host($0) }
        try save(CompactResourceReadings(host: host(0, maximum: true)).frame(width: 40, height: 40)
            .background(WatchPalette.surface).clipShape(Circle()), to: directory.appendingPathComponent("circular-100.png"))
        let sizes = [(156.0, 72.0), (172.0, 76.0), (188.0, 84.0)]
        for style in WatchWidgetStyle.allCases {
            for (width, height) in sizes {
                for variant in ["normal", "stress", "offline", "missing"] {
                    let stress = variant == "stress"
                    var selected = stress ? host(0, maximum: true) : (style == .attention ? hosts[2] : hosts[0])
                    if variant == "offline" { selected.status = .disconnected; selected.sampledAt = now.addingTimeInterval(-2_000) }
                    if variant == "missing" {
                        selected.cpuPercent = nil; selected.memoryPercent = nil; selected.diskPercent = nil
                        selected.receiveBytesPerSecond = nil; selected.sendBytesPerSecond = nil
                        selected.cpuHistory = []; selected.memoryHistory = []
                    }
                    let view = InstrumentWidget(style: style, host: selected, hosts: variant == "normal" ? hosts : [selected, selectedWithNewID(host(1, maximum: stress)), host(2)], now: now)
                        .frame(width: width, height: height).background(WatchPalette.surface).environment(\.colorScheme, .dark)
                    try save(view, to: directory.appendingPathComponent("\(style.rawValue)-\(Int(width))-\(variant).png"))
                }
            }
        }
        let board = VStack(alignment: .leading, spacing: 20) {
            Text("已实现 · 精密仪表").font(.system(size: 27, weight: .semibold)).foregroundStyle(WatchPalette.text)
            Text("原生 SwiftUI 渲染 / 172 × 76 pt / 示例数据").font(.system(size: 15)).foregroundStyle(WatchPalette.secondary)
            LazyVGrid(columns: [GridItem(.fixed(516)), GridItem(.fixed(516))], alignment: .leading, spacing: 26) {
                ForEach(WatchWidgetStyle.allCases) { style in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(style.title).font(.system(size: 17, weight: .medium)).foregroundStyle(WatchPalette.text)
                        InstrumentWidget(style: style, host: style == .attention ? hosts[2] : hosts[0], hosts: hosts, now: now)
                            .frame(width: 172, height: 76).background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                            .scaleEffect(3).frame(width: 516, height: 228)
                    }
                }
            }
        }.padding(28).background(Color.black).environment(\.colorScheme, .dark)
        try save(board, to: directory.appendingPathComponent("widget-gallery.png"), scale: 1)
        print("Rendered 72 size/state samples and widget-gallery.png to \(directory.path)")
    }
    static func selectedWithNewID(_ host: HostSnapshot) -> HostSnapshot {
        var copy = host; copy.hostID = UUID(); return copy
    }
    @MainActor static func save<V: View>(_ view: V, to url: URL, scale: Double = 3) throws {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        guard let cg = renderer.cgImage else { throw CocoaError(.fileWriteUnknown) }
        let bitmap = NSBitmapImageRep(cgImage: cg)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url)
    }
}
