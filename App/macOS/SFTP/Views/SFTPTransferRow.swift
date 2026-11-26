import Foundation
import SwiftUI
import SSHMonCore

struct SFTPTransferRow: View {
    let item: SSHSFTPSession.TransferItem
    let onCancel: () -> Void
    let onReveal: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(item.direction == .upload ? MonitorColor.mint : MonitorColor.blue)

                Text(cleanLabel(item.name))
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                statusAccessory
            }

            if item.isRunning {
                GeometryReader { proxy in
                    Capsule().fill(MonitorColor.line)
                        .overlay(alignment: .leading) {
                            let fraction = item.progressFraction ?? 0.35
                            Capsule().fill(item.direction == .upload ? MonitorColor.mint : MonitorColor.blue)
                                .frame(width: proxy.size.width * fraction)
                        }
                }
                .frame(height: 3)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var statusAccessory: some View {
        switch item.state {
        case .queued:
            HStack(spacing: 4) {
                Text("排队中")
                    .font(.system(size: 8.5))
                    .foregroundStyle(MonitorColor.secondary)
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(.plain)
                .help("取消排队")
            }

        case .running:
            HStack(spacing: 4) {
                let speedText = item.speedBytesPerSecond > 0 ? MetricFormat.rate(item.speedBytesPerSecond) : ""
                let pctText = item.progressFraction.map { String(format: "%.0f%%", $0 * 100) } ?? MetricFormat.bytes(item.transferredBytes)
                Text(speedText.isEmpty ? pctText : "\(pctText) · \(speedText)")
                    .font(.system(size: 8.5))
                    .monospacedDigit()
                    .foregroundStyle(MonitorColor.secondary)
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .buttonStyle(.plain)
                .help("取消传输")
            }

        case .completed(let localURL):
            HStack(spacing: 4) {
                Text("完成")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                if item.direction == .download, let localURL {
                    Button {
                        onReveal(localURL)
                    } label: {
                        Image(systemName: "magnifyingglass.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MonitorColor.blue)
                    }
                    .buttonStyle(.plain)
                    .help("在访达（Finder）中显示文件")
                }
            }

        case .failed(let reason):
            Text("失败")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.red)
                .help(reason)

        case .cancelled:
            Text("已取消")
                .font(.system(size: 8.5))
                .foregroundStyle(MonitorColor.secondary)
        }
    }
}
