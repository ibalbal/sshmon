import SwiftUI

/// Compact collapsible banner surfacing up to 2 concurrent SFTP background transfers,
/// FIFO pending queue items, per-item cancel/retry controls, and clear-completed.
struct MobileSFTPTransferBannerView: View {
    let queue: MobileSFTPTransferQueue
    var onOpenCompletedDownload: ((UUID) -> Void)?
    var hasLocalDownload: ((UUID) -> Bool)?
    var onClearCompleted: (() -> Void)?

    @State private var isExpanded: Bool = true

    private var visibleItems: [MobileSFTPTransferItem] {
        let ordered = queue.items.sorted { lhs, rhs in
            let lp = priority(of: lhs.state)
            let rp = priority(of: rhs.state)
            if lp != rp { return lp < rp }
            return lhs.createdAt < rhs.createdAt
        }
        return isExpanded ? ordered : Array(ordered.prefix(2))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            headerRow

            if isExpanded || queue.items.count <= 2 {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(visibleItems) { item in
                            transferRow(item)
                        }
                    }
                }
                .frame(maxHeight: visibleItems.count > 3 ? 168 : nil)
                .fixedSize(horizontal: false, vertical: visibleItems.count <= 3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(MobilePalette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            if queue.runningCount > 0 {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: "arrow.up.arrow.down.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MobilePalette.accentText)
            }

            summaryText
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)

            Spacer(minLength: 4)

            if queue.completedCount > 0 {
                Button("清除已完成") {
                    queue.clearCompleted()
                    onClearCompleted?()
                }
                .font(MobileType.micro)
                .foregroundStyle(MobilePalette.accentText)
                .buttonStyle(.plain)
            }

            if queue.items.count > 2 {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobilePalette.secondary)
                        .frame(width: 24, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起传输队列" : "展开传输队列")
            }
        }
    }

    @ViewBuilder
    private var summaryText: some View {
        if queue.runningCount > 0 && queue.queuedCount > 0 {
            Text("传输中 \(queue.runningCount) · 排队 \(queue.queuedCount)")
        } else if queue.runningCount > 0 {
            Text("传输中 \(queue.runningCount)/\(queue.maxConcurrent)")
        } else if queue.queuedCount > 0 {
            Text("排队中 \(queue.queuedCount)")
        } else {
            Text("传输记录 \(queue.items.count)")
        }
    }

    private func transferRow(_ item: MobileSFTPTransferItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: iconName(for: item))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconTint(for: item))
                    .frame(width: 16)

                Text(item.fileName)
                    .font(MobileType.captionMedium)
                    .foregroundStyle(MobilePalette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                statusLabel(for: item)
                actionButtons(for: item)
            }

            if case .running = item.state {
                if let total = item.totalBytes, total > 0 {
                    ProgressView(value: item.fraction)
                        .tint(item.direction == .upload ? MobilePalette.accent : MobilePalette.pulse)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(item.direction == .upload ? MobilePalette.accent : MobilePalette.pulse)
                }
            } else if let err = item.failureMessage, !err.isEmpty {
                Text(err)
                    .font(MobileType.micro)
                    .foregroundStyle(MobilePalette.coral)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(MobilePalette.wellBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func statusLabel(for item: MobileSFTPTransferItem) -> some View {
        switch item.state {
        case .queued:
            Text("排队中")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.muted)
        case .running:
            if let total = item.totalBytes, total > 0 {
                let pct = Int((item.fraction * 100).rounded())
                Text("\(formatBytes(item.bytesTransferred))/\(formatBytes(total)) · \(pct)%")
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
            } else {
                Text(formatBytes(item.bytesTransferred))
                    .font(MobileType.monoMicro)
                    .foregroundStyle(MobilePalette.secondary)
            }
        case .completed:
            Text("已完成")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.pulse)
        case .failed:
            Text("失败")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.coral)
        case .cancelled:
            Text("已取消")
                .font(MobileType.monoMicro)
                .foregroundStyle(MobilePalette.muted)
        }
    }

    @ViewBuilder
    private func actionButtons(for item: MobileSFTPTransferItem) -> some View {
        switch item.state {
        case .queued, .running:
            Button {
                queue.cancel(id: item.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(MobilePalette.coral)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消传输")
        case .failed, .cancelled:
            HStack(spacing: 8) {
                Button {
                    queue.retry(id: item.id)
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(MobilePalette.accentText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("重试传输")

                Button {
                    queue.remove(id: item.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除记录")
            }
        case .completed:
            HStack(spacing: 8) {
                if item.direction == .download,
                   hasLocalDownload?(item.id) == true,
                   let onOpen = onOpenCompletedDownload {
                    Button("打开") {
                        onOpen(item.id)
                    }
                    .font(MobileType.micro)
                    .foregroundStyle(MobilePalette.accentText)
                    .buttonStyle(.plain)
                }
                Button {
                    queue.remove(id: item.id)
                    onClearCompleted?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobilePalette.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("移除记录")
            }
        }
    }

    private func iconName(for item: MobileSFTPTransferItem) -> String {
        switch item.state {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "slash.circle"
        case .queued, .running:
            return item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
        }
    }

    private func iconTint(for item: MobileSFTPTransferItem) -> Color {
        switch item.state {
        case .completed: return MobilePalette.pulse
        case .failed: return MobilePalette.coral
        case .cancelled, .queued: return MobilePalette.muted
        case .running:
            return item.direction == .upload ? MobilePalette.accentText : MobilePalette.pulse
        }
    }

    private func priority(of state: MobileSFTPTransferState) -> Int {
        switch state {
        case .running: return 0
        case .queued: return 1
        case .failed: return 2
        case .cancelled: return 3
        case .completed: return 4
        }
    }

    private func formatBytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(value, UInt64(Int64.max))), countStyle: .file)
    }
}
