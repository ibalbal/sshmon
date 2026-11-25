import AppKit
import SwiftUI
import SSHMonShared

@main
struct RenderWatch {
    @MainActor static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/watch-design-preview", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_120)
        let sample = now.addingTimeInterval(-120)

        func host(_ index: Int, maximum: Bool = false) -> HostSnapshot {
            let cpu = maximum ? 100.0 : [23.0, 13, 94][index]
            return HostSnapshot(
                hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: maximum ? "production-eu-west-very-long-hostname" : ["production-01", "mysql-01", "worker-01"][index],
                status: .connected,
                sampledAt: sample,
                cpuPercent: cpu,
                memoryPercent: maximum ? 100 : [62, 79, 42][index],
                receiveBytesPerSecond: maximum ? 999_000_000_000 : 2_400_000,
                sendBytesPerSecond: maximum ? 100_000_000_000 : 186_000,
                diskPercent: maximum ? 100 : [48, 65, 76][index],
                cpuHistory: (0..<30).map { SnapshotPoint(sampledAt: sample.addingTimeInterval(Double($0 - 29) * 2), value: min(100, max(0, cpu + sin(Double($0) * 0.7) * 7))) },
                memoryHistory: (0..<30).map { SnapshotPoint(sampledAt: sample.addingTimeInterval(Double($0 - 29) * 2), value: [62.0, 79, 42][index] + sin(Double($0) * 0.2) * 2) }
            )
        }

        let hosts = (0..<3).map { host($0) }

        // 1. Existing Widget & Complication Previews (72 size/state samples + gallery)
        try save(
            CompactResourceReadings(host: host(0, maximum: true)).frame(width: 40, height: 40)
                .background(WatchPalette.surface).clipShape(Circle()),
            to: directory.appendingPathComponent("circular-100.png")
        )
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
                    let view = InstrumentWidget(
                        style: style,
                        host: selected,
                        hosts: variant == "normal" ? hosts : [selected, selectedWithNewID(host(1, maximum: stress)), host(2)],
                        now: now
                    )
                    .frame(width: width, height: height)
                    .background(WatchPalette.surface)
                    .environment(\.colorScheme, .dark)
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

        // 2. W7: Three New Watch App Screens (Home, Host Detail, Sync Status)
        let prodCPUValues: [Double] = [40, 44, 48, 55, 53, 64, 70, 75, 82, 85, 88, 92, 94]
        let prodHost = HostSnapshot(
            hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            name: "prod-01",
            status: .connected,
            sampledAt: sample,
            cpuPercent: 94,
            memoryPercent: 42,
            temperatureCelsius: 52,
            receiveBytesPerSecond: 2_400_000,
            sendBytesPerSecond: 186_000,
            diskPercent: 63,
            cpuHistory: prodCPUValues.enumerated().map { idx, val in
                SnapshotPoint(sampledAt: sample.addingTimeInterval(Double(idx - (prodCPUValues.count - 1)) * 5), value: val)
            }
        )
        let mysqlHost = HostSnapshot(
            hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            name: "mysql-01",
            status: .connected,
            sampledAt: sample,
            cpuPercent: 12,
            memoryPercent: 78,
            diskPercent: 40
        )
        let stagingHost = HostSnapshot(
            hostID: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            name: "staging",
            status: .disconnected,
            sampledAt: now.addingTimeInterval(-300)
        )

        let homeScreen = watchBezel {
            WatchHomeRenderScreen(hosts: [prodHost, mysqlHost, stagingHost])
        }
        let detailScreen = watchBezel {
            WatchDetailRenderScreen(host: prodHost)
        }
        let syncScreen = watchBezel {
            WatchSyncRenderScreen()
        }

        try save(homeScreen, to: directory.appendingPathComponent("watch-home.png"), scale: 2)
        try save(detailScreen, to: directory.appendingPathComponent("watch-detail.png"), scale: 2)
        try save(syncScreen, to: directory.appendingPathComponent("watch-sync.png"), scale: 2)

        let appShowcase = VStack(alignment: .leading, spacing: 18) {
            Text("Apple Watch · Server Ops OLED 三屏实现（原生 SwiftUI 渲染）")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(WatchPalette.text)
            HStack(spacing: 24) {
                showcaseCard(title: "首页：纯黑 OLED 运维列表") { homeScreen }
                showcaseCard(title: "主机详情：CPU 曲线 + 硬件读数") { detailScreen }
                showcaseCard(title: "同步状态：克制通道与操作") { syncScreen }
            }
        }
        .padding(24)
        .background(Color(red: 0.118, green: 0.129, blue: 0.141))
        .environment(\.colorScheme, .dark)

        try save(appShowcase, to: directory.appendingPathComponent("watch-app-screens.png"), scale: 2)
        print("Rendered 72 widget samples, widget-gallery.png, watch-home.png, watch-detail.png, watch-sync.png, and watch-app-screens.png to \(directory.path)")
    }

    @MainActor
    static func watchBezel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: 198, height: 242, alignment: .top)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 36, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 36, style: .continuous)
                    .strokeBorder(Color(red: 0.169, green: 0.180, blue: 0.192), lineWidth: 6)
            )
            .environment(\.colorScheme, .dark)
    }

    @MainActor
    static func showcaseCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(WatchPalette.secondary)
        }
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

// MARK: - Native SwiftUI Watch App Screen Renderers (Pure OLED Server Ops)

private struct WatchHomeRenderScreen: View {
    let hosts: [HostSnapshot]

    var body: some View {
        ZStack(alignment: .top) {
            Color.black

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("服务器")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(WatchPalette.text)
                    Spacer()
                    Text("12:03")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(WatchPalette.secondary)
                }
                .padding(.horizontal, 2)

                // Compact Server Ops Status Strip
                HStack(spacing: 5) {
                    Circle().fill(WatchPalette.warning).frame(width: 6, height: 6)
                    Text("1 高载 · 1 离线")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(WatchPalette.warning)
                    Spacer()
                    Text("5/6")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WatchPalette.text)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))

                VStack(spacing: 5) {
                    ForEach(hosts) { host in
                        let isOffline = host.status == .disconnected
                        let isHot = !isOffline && (host.cpuPercent ?? 0) >= 90
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 4) {
                                Text(host.name)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(isOffline ? WatchPalette.secondary : WatchPalette.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if isOffline {
                                    Text("离线")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(WatchPalette.critical)
                                } else {
                                    Text(WatchFormat.percent(host.cpuPercent))
                                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isHot ? WatchPalette.warning : WatchPalette.text)
                                }
                            }
                            if !isOffline {
                                WatchMetricCapsuleBar(
                                    value: host.cpuPercent,
                                    primaryTint: WatchPalette.opsBlueText,
                                    height: 3.5
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                }

                Spacer(minLength: 0)

                Text("12:03 · iPhone")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(WatchPalette.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }
}

private struct WatchDetailRenderScreen: View {
    let host: HostSnapshot

    var body: some View {
        ZStack(alignment: .top) {
            Color.black

            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Text("‹ \(host.name)")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(WatchPalette.text)
                    Spacer()
                    Text("12:03")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(WatchPalette.secondary)
                }
                .padding(.horizontal, 2)

                // Hero CPU Load + Trend Card
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("CPU LOAD")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WatchPalette.secondary)
                        Spacer()
                        Text("94%")
                            .font(.system(size: 23, weight: .bold, design: .monospaced))
                            .foregroundStyle(WatchPalette.warning)
                    }
                    ResourceCurve(cpu: host.cpuHistory, memory: [], stale: false, filledGradient: true)
                        .frame(height: 26)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                // 2-Column MEM / DISK
                HStack(spacing: 6) {
                    specTile(label: "MEM", value: WatchFormat.percent(host.memoryPercent), tint: WatchPalette.opsBlueText)
                    specTile(label: "DISK", value: WatchFormat.percent(host.diskPercent), tint: WatchPalette.text)
                }

                HStack {
                    Text("↓\(WatchFormat.rate(host.receiveBytesPerSecond, compact: true))  ↑\(WatchFormat.rate(host.sendBytesPerSecond, compact: true))")
                        .foregroundStyle(WatchPalette.secondary)
                    Spacer(minLength: 4)
                    Text("52°C")
                        .foregroundStyle(WatchPalette.text)
                }
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Spacer(minLength: 0)

                Text("设为表盘主机")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .background(WatchPalette.opsBlue, in: Capsule())
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }

    private func specTile(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(WatchPalette.secondary)
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct WatchSyncRenderScreen: View {
    var body: some View {
        ZStack(alignment: .top) {
            Color.black

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("✕ 同步")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(WatchPalette.text)
                    Spacer()
                    Text("12:03")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(WatchPalette.secondary)
                }
                .padding(.horizontal, 2)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(WatchPalette.opsGreen)
                            .frame(width: 7, height: 7)
                        Text("iPhone 已连接")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(WatchPalette.text)
                    }
                    Text("12:03 · 蓝牙通道")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(WatchPalette.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 13, style: .continuous))

                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11, weight: .bold))
                    Text("立即同步")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(WatchPalette.opsBlue, in: Capsule())

                HStack {
                    Text("表盘组件")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WatchPalette.text)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(WatchPalette.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 31)
                .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack {
                    Text("诊断与断开")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(WatchPalette.text)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(WatchPalette.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 31)
                .background(WatchPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }
}
