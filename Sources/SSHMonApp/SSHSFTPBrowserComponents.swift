import AppKit
import Quartz
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore

struct SFTPEntryRow: View {
    let entry: SFTPDirectoryEntry
    let isSelected: Bool
    var isExternallyEdited: Bool = false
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
        !entry.navigatesAsDirectory && (entry.size ?? 0) <= SSHSFTPClient.maxEditableTextBytes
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
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(MonitorColor.mint)
                            .help("正在监听本机编辑器保存并自动回传")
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
            extractDroppedFileURLs(from: providers, completion: onDropIntoFolder)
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

// MARK: - Finder Drag-Out File Promise Support

enum SFTPFilePromiseItemProvider {
    private final class CompletionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ((URL?, Bool, (any Error)?) -> Void)?

        init(_ handler: @escaping (URL?, Bool, (any Error)?) -> Void) {
            self.handler = handler
        }

        func finish(_ url: URL?, _ inPlace: Bool, _ error: (any Error)?) {
            let callback = lock.withLock { () -> ((URL?, Bool, (any Error)?) -> Void)? in
                defer { handler = nil }
                return handler
            }
            callback?(url, inPlace, error)
        }
    }

    static func stagePromisedFile(
        for entry: SFTPDirectoryEntry,
        in baseDirectory: URL = FileManager.default.temporaryDirectory,
        performDownload: @escaping @Sendable (SFTPDirectoryEntry, URL) async throws -> Void
    ) async throws -> (stagingDir: URL, stagedURL: URL) {
        let stagingDir = baseDirectory
            .appendingPathComponent("sshmon-dragout-\(UUID().uuidString)", isDirectory: true)
        let stagedURL = stagingDir.appendingPathComponent(entry.name)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        do {
            try await performDownload(entry, stagedURL)
            return (stagingDir, stagedURL)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            throw error
        }
    }

    static func make(
        for entry: SFTPDirectoryEntry,
        performDownload: @escaping @Sendable (SFTPDirectoryEntry, URL) async throws -> Void
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let contentType: UTType
        if entry.navigatesAsDirectory {
            contentType = .folder
        } else {
            let ext = (entry.name as NSString).pathExtension
            let candidateType = ext.isEmpty ? nil : UTType(filenameExtension: ext)
            contentType = (candidateType?.isDynamic == false ? candidateType : nil) ?? .data
        }
        provider.registerFileRepresentation(
            forTypeIdentifier: contentType.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let box = CompletionBox(completion)
            let progress = Progress(totalUnitCount: max(1, Int64(entry.size ?? 1)))
            let task = Task {
                do {
                    let (stagingDir, stagedURL) = try await stagePromisedFile(
                        for: entry,
                        performDownload: performDownload
                    )
                    progress.completedUnitCount = progress.totalUnitCount
                    box.finish(stagedURL, false, nil)
                    try? await Task.sleep(for: .seconds(2))
                    try? FileManager.default.removeItem(at: stagingDir)
                } catch {
                    box.finish(nil, false, error)
                }
            }
            progress.cancellationHandler = {
                task.cancel()
            }
            return progress
        }
        provider.registerObject(entry.path as NSString, visibility: .ownProcess)
        return provider
    }
}

private func extractDroppedFileURLs(from providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var urls: [URL] = []
        func append(_ url: URL) {
            lock.lock(); urls.append(url); lock.unlock()
        }
    }
    let box = Box()
    let group = DispatchGroup()
    for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            if let url, url.isFileURL {
                box.append(url)
            }
            group.leave()
        }
    }
    group.notify(queue: .main) {
        if !box.urls.isEmpty {
            completion(box.urls)
        }
    }
}

// MARK: - Native AppKit Drag-Excluding & File-Drop Container

struct SFTPDropSurface<Content: View>: NSViewRepresentable {
    @Binding var isTargeted: Bool
    var quickLookController: SFTPQuickLookController? = nil
    let onDropURLs: ([URL]) -> Void
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> SFTPInteractiveHostView<Content> {
        let view = SFTPInteractiveHostView(rootView: content())
        view.quickLookController = quickLookController
        view.onTargetChanged = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        view.onDropFileURLs = onDropURLs
        return view
    }

    func updateNSView(_ nsView: SFTPInteractiveHostView<Content>, context: Context) {
        nsView.hosting.rootView = content()
        nsView.quickLookController = quickLookController
        nsView.onTargetChanged = { targeted in
            if isTargeted != targeted {
                isTargeted = targeted
            }
        }
        nsView.onDropFileURLs = onDropURLs
    }
}

final class SFTPInteractiveHostView<Content: View>: NSView, FloatingDragExcluding {
    let hosting: NSHostingView<Content>
    weak var quickLookController: SFTPQuickLookController?
    var onTargetChanged: ((Bool) -> Void)?
    var onDropFileURLs: (([URL]) -> Void)?

    init(rootView: Content) {
        self.hosting = NSHostingView(rootView: rootView)
        super.init(frame: .zero)
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private func isInternalDrag(_ sender: any NSDraggingInfo) -> Bool {
        if let sourceView = sender.draggingSource as? NSView, sourceView.isDescendant(of: self) {
            return true
        }
        return false
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalDrag(sender), hasFileURLs(in: sender) else { return [] }
        onTargetChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalDrag(sender), hasFileURLs(in: sender) else {
            onTargetChanged?(false)
            return []
        }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargetChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onTargetChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onTargetChanged?(false)
        guard !isInternalDrag(sender) else { return false }
        let urls = (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        onDropFileURLs?(urls)
        return true
    }

    private func hasFileURLs(in sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }

    override nonisolated func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            quickLookController != nil
        }
    }

    override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard Thread.isMainThread else { return }
        let rawPanel = panel
        MainActor.assumeIsolated {
            guard let controller = quickLookController else { return }
            rawPanel?.dataSource = controller
            rawPanel?.delegate = controller
        }
    }

    override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard Thread.isMainThread else { return }
        let rawPanel = panel
        MainActor.assumeIsolated {
            guard let controller = quickLookController else { return }
            if (rawPanel?.dataSource as AnyObject?) === controller {
                rawPanel?.dataSource = nil
                rawPanel?.delegate = nil
            }
        }
    }
}
