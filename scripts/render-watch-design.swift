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
            Text("Apple Watch · 三屏界面实现（原生 SwiftUI 渲染）")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(WatchPalette.text)
            HStack(spacing: 24) {
                showcaseCard(title: "首页：总览圆环 + 迷你圆环") { homeScreen }
                showcaseCard(title: "主机详情：三大圆环 + 趋势") { detailScreen }
                showcaseCard(title: "同步状态：简洁操作 + 高级入口") { syncScreen }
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

// MARK: - Native SwiftUI Watch App Screen Renderers (using real WatchRings & WatchDesign tokens)

private struct WatchHomeRenderScreen: View {
    let hosts: [HostSnapshot]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("服务器")
                    .font(.system(.title3, design: .rounded).bold())
                    .foregroundStyle(WatchPalette.accent)
                Spacer()
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WatchPalette.text)
                    .frame(width: 26, height: 26)
                    .background(WatchPalette.chip, in: Circle())
            }

            HStack(spacing: 10) {
                WatchOverviewRing(
                    normalCount: 12,
                    attentionCount: 2,
                    offlineCount: 1,
                    size: 54,
                    lineWidth: 6,
                    animateOnAppear: false
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("需关注 2")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(WatchPalette.warning)
                    Text("prod-01")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(WatchPalette.text)
                    Text("CPU 94%")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(WatchPalette.warning)
                }
                Spacer(minLength: 0)
            }

            VStack(spacing: 4) {
                ForEach(hosts) { host in
                    let isOffline = host.status == .disconnected
                    HStack(spacing: 6) {
                        Text(host.name)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(isOffline ? WatchPalette.secondary : WatchPalette.text)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if isOffline {
                            Text("离线")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(WatchPalette.critical)
                        } else {
                            HStack(spacing: 4) {
                                WatchRing(value: host.cpuPercent, size: 14, lineWidth: 2.5, animateOnAppear: false)
                                WatchRing(value: host.memoryPercent, size: 14, lineWidth: 2.5, animateOnAppear: false)
                                WatchRing(value: host.diskPercent, size: 14, lineWidth: 2.5, animateOnAppear: false)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }

            Text("12:03 · iPhone")
                .font(.system(size: 9, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(WatchPalette.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
}

private struct WatchDetailRenderScreen: View {
    let host: HostSnapshot

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(WatchPalette.text)
                    .frame(width: 28, height: 28)
                    .background(WatchPalette.chip, in: Circle())
                Text(host.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(WatchPalette.text)
                Spacer()
            }

            HStack(spacing: 6) {
                detailRing(label: "CPU", value: host.cpuPercent)
                detailRing(label: "内存", value: host.memoryPercent)
                detailRing(label: "磁盘", value: host.diskPercent)
            }

            VStack(alignment: .leading, spacing: 5) {
                ResourceCurve(cpu: host.cpuHistory, memory: [], stale: false)
                    .frame(height: 24)
                HStack {
                    Text("↓ \(WatchFormat.rate(host.receiveBytesPerSecond, compact: true))  ↑ \(WatchFormat.rate(host.sendBytesPerSecond, compact: true))")
                        .foregroundStyle(WatchPalette.flow)
                    Spacer(minLength: 4)
                    Text("52°C")
                        .foregroundStyle(WatchPalette.text)
                }
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Text("更新于 12:03:18")
                .font(.system(size: 9, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(WatchPalette.secondary)

            Text("设为表盘主机")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(WatchPalette.text)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(WatchPalette.surface, in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private func detailRing(label: String, value: Double?) -> some View {
        VStack(spacing: 3) {
            WatchRing(value: value, size: 46, lineWidth: 5.5, showValueLabel: true, animateOnAppear: false)
            Text(label)
                .font(.system(size: 9.5, design: .rounded))
                .foregroundStyle(WatchPalette.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct WatchSyncRenderScreen: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WatchPalette.text)
                    .frame(width: 28, height: 28)
                    .background(WatchPalette.chip, in: Circle())
                Text("同步")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(WatchPalette.text)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(WatchPalette.accent)
                        .frame(width: 8, height: 8)
                    Text("iPhone 已连接")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(WatchPalette.text)
                }
                Text("上次同步 12:03 · iPhone 蓝牙")
                    .font(.system(size: 10, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(WatchPalette.secondary)
            }
            .padding(.horizontal, 2)

            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .bold))
                Text("立即同步")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
            }
            .foregroundStyle(WatchPalette.accentInk)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(WatchPalette.accent, in: Capsule())

            HStack {
                Text("管理表盘组件")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(WatchPalette.text)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WatchPalette.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 33)
            .background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack {
                Text("高级")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(WatchPalette.text)
                Spacer()
                Text("诊断 · 断开")
                    .font(.system(size: 9.5, design: .rounded))
                    .foregroundStyle(WatchPalette.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WatchPalette.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 33)
            .background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }
}
