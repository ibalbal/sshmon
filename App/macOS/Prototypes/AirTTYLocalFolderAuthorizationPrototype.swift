import AppKit
import SwiftUI

struct AirTTYLocalFolderAuthorizationPrototype: View {
    enum Scene: String, CaseIterable {
        case firstOpen = "first-open"
        case blockedPath = "blocked-path"
        case appStoreSettings = "app-store-settings"
        case directSettings = "direct-settings"

        var isSettings: Bool {
            self == .appStoreSettings || self == .directSettings
        }
    }

    private struct Folder: Identifiable {
        let url: URL
        var bookmark: Data?
        var id: URL { url }
        var name: String { url.lastPathComponent }
    }

    private let scene: Scene
    private static let exampleDirectory = "/Users/lin/Documents/Release"
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var folders: [Folder]
    @State private var showsIntroduction: Bool
    @State private var isTerminalClosed = false
    @State private var showsSettings = false
    @State private var pendingRevocation: Folder?
    @State private var isChoosing = false
    @State private var notice: String?

    init(scene: Scene) {
        self.scene = scene
        _showsIntroduction = State(initialValue: scene == .firstOpen)
        _folders = State(initialValue: scene == .appStoreSettings ? [
            Folder(url: URL(filePath: "/Users/lin/Projects/AirTTY")),
            Folder(url: URL(filePath: "/Users/lin/Documents/Notes")),
        ] : [])
    }

    var body: some View {
        Group {
            if scene.isSettings {
                settings(direct: scene == .directSettings)
            } else {
                workspace
                    .sheet(isPresented: $showsSettings) {
                        settings(direct: false)
                            .frame(minWidth: 500, idealWidth: 760, minHeight: 400)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { showsSettings = false }
                                        .keyboardShortcut(.cancelAction)
                                }
                            }
                    }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .controlSize(typeSize.isAccessibilitySize ? .extraLarge : .large)
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            Label("本机终端", systemImage: "terminal")
                .airttyConnectionPromptFont(.headline, weight: .semibold)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 13)
                .background(.bar)
                .accessibilityAddTraits(.isHeader)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if isTerminalClosed {
                        Button {
                            isTerminalClosed = false
                        } label: {
                            Text("打开本机终端").airttyConnectionPromptFont(.body)
                        }
                        .keyboardShortcut(.defaultAction)
                    } else if showsIntroduction {
                        introduction
                    } else {
                        transcript
                        if scene == .blockedPath && !hasAccessToExampleDirectory {
                            blockedPath
                        }
                        Button {
                            showsSettings = true
                        } label: {
                            Text("文件夹访问…").airttyConnectionPromptFont(.body)
                        }
                    }
                    if let notice { feedback(notice) }
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("本机终端的文件访问")
                .airttyConnectionPromptFont(.title, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            Text("App Store 版从 AirTTY 的专用主目录启动终端。\n你可以运行 macOS 系统命令。")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 14) {
                permissionDetail(
                    "可以访问", symbol: "folder",
                    description: "可以读写 AirTTY 的专用主目录和你授权的文件夹，也能读取 macOS 允许访问的系统文件。"
                )
                permissionDetail(
                    "需要授权", symbol: "lock",
                    description: "桌面、文稿等个人文件夹。macOS 可能会限制部分位置。"
                )
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { introductionActions }
                VStack(alignment: .leading, spacing: 10) { introductionActions }
            }
        }
        .airttyConnectionPromptFont(.body)
        .frame(maxWidth: 620, alignment: .leading)
    }

    @ViewBuilder
    private var introductionActions: some View {
        Button {
            showsIntroduction = false
        } label: {
            Text("打开终端").airttyConnectionPromptFont(.body, weight: .semibold)
        }
        .buttonStyle(.borderedProminent)
        .tint(.airttyConnectionActionFill)
        .keyboardShortcut(.defaultAction)
        authorizeButton()
        Button(role: .cancel) {
            isTerminalClosed = true
        } label: {
            Text("取消").airttyConnectionPromptFont(.body)
        }
        .keyboardShortcut(.cancelAction)
    }

    private var hasAccessToExampleDirectory: Bool {
        let requested = URL(filePath: Self.exampleDirectory).standardizedFileURL.pathComponents
        return folders.contains { requested.starts(with: $0.url.standardizedFileURL.pathComponents) }
    }

    private var blockedPath: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                permissionDetail(
                    "此文件夹需要授权", symbol: "lock",
                    description: "要在终端里打开 Release，请授权该文件夹后重试。"
                )
                Text(Self.exampleDirectory)
                    .airttyConnectionPromptFont(.body, design: .monospaced)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                authorizeButton(startingAt: URL(filePath: Self.exampleDirectory).deletingLastPathComponent())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private var transcript: some View {
        let lines = scene == .blockedPath
            ? "~ % cd \(Self.exampleDirectory)\ncd: operation not permitted: \(Self.exampleDirectory)\n~ %"
            : "~ % pwd\n/Users/lin/Library/Containers/com.airtty.mac/Data\n~ %"
        return Text(verbatim: lines)
            .airttyConnectionPromptFont(.body, design: .monospaced)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("终端输出。\(lines)")
    }

    private func settings(direct: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("文件夹访问")
                        .airttyConnectionPromptFont(.title, weight: .semibold)
                        .accessibilityAddTraits(.isHeader)
                    Text(direct ? "官网直装版" : "App Store 版")
                        .airttyConnectionPromptFont(.headline, weight: .semibold)
                    Text(direct
                         ? "本机终端从你的用户主目录启动，并使用 macOS 的文件权限。"
                         : "本机终端默认打开 AirTTY 的专用主目录。你可以授权终端访问其他文件夹。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("已授权的文件夹")
                            .airttyConnectionPromptFont(.headline, weight: .semibold)
                            .accessibilityAddTraits(.isHeader)
                        if folders.isEmpty {
                            Text(direct ? "此版本无需管理 AirTTY 文件夹授权。" : "尚未授权任何文件夹。")
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ForEach(folders) { folder in
                                Divider()
                                authorizedRow(folder)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                authorizeButton(disabled: direct)
                if direct {
                    Text("文件夹授权仅在 App Store 版中可用。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice { feedback(notice) }
            }
            .airttyConnectionPromptFont(.body)
            .padding(28)
            .frame(maxWidth: 800, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert("撤销文件夹访问？", isPresented: revocationPresented, presenting: pendingRevocation) { folder in
            Button("取消", role: .cancel) {}
            Button("撤销访问", role: .destructive) {
                folders.removeAll { $0.id == folder.id }
                notice = "已撤销对「\(folder.name)」的访问。"
            }
        } message: { folder in
            Text("AirTTY 将失去对「\(folder.name)」的访问权限。文件会保留在原处。")
        }
    }

    private func authorizedRow(_ folder: Folder) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 20) {
                folderIdentity(folder)
                Spacer(minLength: 8)
                revokeButton(folder)
            }
            VStack(alignment: .leading, spacing: 8) {
                folderIdentity(folder)
                revokeButton(folder)
            }
        }
    }

    private func folderIdentity(_ folder: Folder) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(folder.name, systemImage: "folder")
                .airttyConnectionPromptFont(.headline, weight: .semibold)
            Text(folder.url.path(percentEncoded: false))
                .airttyConnectionPromptFont(.body, design: .monospaced)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func revokeButton(_ folder: Folder) -> some View {
        Button {
            pendingRevocation = folder
        } label: {
            Text("撤销访问…").airttyConnectionPromptFont(.body)
        }
        .accessibilityLabel("撤销对\(folder.name)的访问")
    }

    private var revocationPresented: Binding<Bool> {
        Binding(
            get: { pendingRevocation != nil },
            set: { isPresented in
                if !isPresented { pendingRevocation = nil }
            }
        )
    }

    private func permissionDetail(_ title: String, symbol: String, description: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol)
                .airttyConnectionPromptFont(.headline, weight: .semibold)
            Text(description)
                .airttyConnectionPromptFont(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func feedback(_ message: String) -> some View {
        Text(message)
            .airttyConnectionPromptFont(.body)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private func authorizeButton(startingAt directory: URL? = nil, disabled: Bool = false) -> some View {
        Button {
            chooseFolder(startingAt: directory)
        } label: {
            Text("授权文件夹…").airttyConnectionPromptFont(.body)
        }
        .disabled(disabled || isChoosing)
    }

    private func chooseFolder(startingAt directory: URL?) {
        let panel = NSOpenPanel()
        panel.title = "授权文件夹"
        panel.message = "允许本机终端访问所选文件夹。"
        panel.prompt = "授权"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory
        isChoosing = true
        notice = nil

        let complete: (NSApplication.ModalResponse) -> Void = { response in
            isChoosing = false
            guard response == .OK, let url = panel.url else { return }
            do {
                let bookmark = try url.bookmarkData(
                    options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
                )
                if let index = folders.firstIndex(where: { $0.id == url }) {
                    folders[index].bookmark = bookmark
                } else {
                    folders.append(Folder(url: url, bookmark: bookmark))
                }
                notice = "已授权「\(url.lastPathComponent)」。"
            } catch {
                notice = "无法保存「\(url.lastPathComponent)」的访问权限。请重新选择该文件夹。"
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: complete)
        } else {
            panel.begin(completionHandler: complete)
        }
    }
}

#Preview("首次打开本机终端") {
    AirTTYLocalFolderAuthorizationPrototype(scene: .firstOpen)
        .frame(width: 820, height: 500)
}

#Preview("访问需要授权的路径") {
    AirTTYLocalFolderAuthorizationPrototype(scene: .blockedPath)
        .frame(width: 820, height: 500)
}

#Preview("App Store 版设置") {
    AirTTYLocalFolderAuthorizationPrototype(scene: .appStoreSettings)
        .frame(width: 820, height: 500)
}

#Preview("官网直装版设置") {
    AirTTYLocalFolderAuthorizationPrototype(scene: .directSettings)
        .frame(width: 820, height: 500)
}
