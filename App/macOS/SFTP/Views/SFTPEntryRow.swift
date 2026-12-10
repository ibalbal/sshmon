import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore
import SSHMonSSHMac

struct SFTPEntryRow: View {
    let entry: SFTPDirectoryEntry
    let isSelected: Bool
    var isExternallyEdited: Bool = false
    var externalEditError: String? = nil
    let onSelect: () -> Void
    let onActivate: () -> Void
    var onQuickLook: (() -> Void)? = nil
    let onQuickEdit: () -> Void
    let onDownload: () -> Void
    let onDropIntoFolder: ([URL]) -> Void
    let makeDragOutProvider: () -> NSItemProvider

    @State private var hovered = false
    @State private var folderDropTargeted = false

    private var canQuickEdit: Bool {
        !entry.navigatesAsDirectory && (entry.size ?? 0) <= SFTPStreamClient.maxEditableTextBytes
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: iconSymbol)
                .font(.system(size: 11.5))
                .foregroundStyle(iconTint)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(cleanLabel(entry.name))
                        .font(.system(size: 11, weight: entry.navigatesAsDirectory ? .medium : .regular))
                        .foregroundStyle(entry.isHidden ? MonitorColor.secondary : MonitorColor.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if isExternallyEdited {
                        if let externalEditError {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(MonitorColor.copper)
                                .help("外部编辑自动回传失败：\(externalEditError)")
                                .accessibilityLabel("外部编辑自动回传失败")
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(MonitorColor.mint)
                                .help("正在监听本机编辑器保存并自动回传")
                        }
                    }
                }

                HStack(spacing: 5) {
                    Text(entry.navigatesAsDirectory ? (entry.kind == .symlink ? "链接目录" : "文件夹") : MetricFormat.bytes(entry.size))
                        .monospacedDigit()
                    Text("·")
                    Text(entry.octalPermissions)
                        .monospacedDigit()
                    if let modified = entry.modifiedAt {
                        Text("·")
                        Text(Self.shortDateFormatter.string(from: modified))
                            .monospacedDigit()
                    }
                }
                .font(.system(size: 8.5))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if hovered || isSelected {
                HStack(spacing: 2) {
                    if !entry.navigatesAsDirectory, let onQuickLook {
                        Button(action: onQuickLook) {
                            Image(systemName: "eye")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(MonitorColor.secondary)
                                .frame(width: 18, height: 20)
                        }
                        .buttonStyle(MonitorControlStyle(icon: true))
                        .help("快速预览 (空格)")
                    }

                    if canQuickEdit {
                        Button(action: onQuickEdit) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(MonitorColor.secondary)
                                .frame(width: 18, height: 20)
                        }
                        .buttonStyle(MonitorControlStyle(icon: true))
                        .help("内置快速查看 / 编辑文本")
                    }

                    Button(action: onDownload) {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MonitorColor.mint)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help(entry.navigatesAsDirectory ? "下载此文件夹…" : "下载此文件…（也可直接拖出到桌面下载）")

                    if entry.navigatesAsDirectory {
                        Button(action: onActivate) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(MonitorColor.secondary)
                                .frame(width: 16, height: 20)
                        }
                        .buttonStyle(MonitorControlStyle(icon: true))
                        .help("打开此目录")
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(folderDropTargeted
                      ? MonitorColor.mint.opacity(0.22)
                      : (isSelected ? MonitorColor.mint.opacity(0.14) : (hovered ? MonitorColor.line.opacity(0.65) : .clear)))
        )
        .overlay {
            if folderDropTargeted || isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(MonitorColor.mint.opacity(folderDropTargeted ? 0.85 : 0.35), lineWidth: 0.75)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                onActivate()
            } else {
                onSelect()
            }
        }
        .onHover { hovered = $0 }
        .onDrag {
            makeDragOutProvider()
        }
        .onDrop(of: [UTType.fileURL], isTargeted: Binding(
            get: { entry.navigatesAsDirectory && folderDropTargeted },
            set: { folderDropTargeted = entry.navigatesAsDirectory && $0 }
        )) { providers in
            guard entry.navigatesAsDirectory else { return false }
            SFTPFilePromiseItemProvider.extractDroppedFileURLs(from: providers, completion: onDropIntoFolder)
            return true
        }
        .help("\(entry.path) · \(entry.permissionText)\(entry.navigatesAsDirectory ? "（双击打开，右键更多操作）" : "（空格快速预览，双击下载，右键外部编辑自动回传）")")
    }

    private var iconSymbol: String {
        if entry.kind == .symlink {
            return entry.targetIsDirectory ? "folder.fill.badge.person.crop" : "link"
        }
        if entry.navigatesAsDirectory {
            return "folder.fill"
        }
        let lower = entry.name.lowercased()
        if lower.hasSuffix(".gz") || lower.hasSuffix(".tar") || lower.hasSuffix(".zip") || lower.hasSuffix(".xz") {
            return "archivebox"
        }
        if lower.hasSuffix(".sh") || lower.hasSuffix(".py") || lower.hasSuffix(".go") || lower.hasSuffix(".js") || lower.hasSuffix(".ts") {
            return "chevron.left.forwardslash.chevron.right"
        }
        if lower.hasSuffix(".yml") || lower.hasSuffix(".yaml") || lower.hasSuffix(".json") || lower.hasSuffix(".conf") || lower.hasSuffix(".env") {
            return "gearshape.2"
        }
        if lower.hasSuffix(".log") || lower.hasSuffix(".txt") || lower.hasSuffix(".md") {
            return "doc.text"
        }
        return "doc"
    }

    private var iconTint: Color {
        if entry.navigatesAsDirectory {
            return MonitorColor.blue
        }
        if entry.kind == .symlink {
            return MonitorColor.mint
        }
        return MonitorColor.secondary
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}
