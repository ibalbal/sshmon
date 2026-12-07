import SwiftUI

struct DockDisk: View {
    let readings: DockReadings

    var body: some View {
        HStack(spacing: 3) {
            Text("磁盘").font(.system(size: 10)).fixedSize()
            GeometryReader { geometry in
                RoundedRectangle(cornerRadius: 3).fill(MonitorColor.line)
                    .overlay(alignment: .leading) {
                        if let value = readings.diskPercent {
                            RoundedRectangle(cornerRadius: 3)
                                .fill((value >= 90 ? MonitorColor.copper : MonitorColor.mint).opacity(0.25))
                                .frame(width: geometry.size.width * min(1, max(0, value / 100)))
                        }
                    }
                    .overlay {
                        Text(readings.disk).font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MonitorColor.text).monospacedDigit().lineLimit(1)
                    }
            }.frame(height: 14)
        }.foregroundStyle(MonitorColor.secondary)
            .help("磁盘 \(readings.mount)：容量占用 \(readings.disk)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("磁盘容量占用 \(readings.disk)")
    }
}
