import AppKit
import SwiftUI
import SSHMonCore

struct TerminalCommandPaletteView: View {
    @Bindable var controller: TerminalCommandPaletteController
    @FocusState private var searchFocused: Bool
    @FocusState private var focusedVariableName: String?
    @FocusState private var createTitleFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let error = controller.commandError {
                Text(error).foregroundStyle(.red).padding(8)
            }
            switch controller.mode {
            case .browse:
                browseContent
            case .variablePrompt(let snippet):
                variablePromptContent(snippet)
            case .createSnippet:
                createSnippetContent
            }
        }
        .frame(width: 600, height: 430)
        .foregroundStyle(MonitorColor.text)
        .background(MonitorColor.background.opacity(0.98))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(MonitorColor.border, lineWidth: 0.9)
        }
        .onChange(of: controller.isPresented) { _, presented in
            if presented, controller.mode == .browse {
                searchFocused = true
            }
        }
        .onChange(of: controller.mode) { _, nextMode in
            switch nextMode {
            case .browse:
                searchFocused = true
            case .variablePrompt(let snippet):
                focusedVariableName = snippet.variables.first?.name
            case .createSnippet:
                createTitleFocused = true
            }
        }
        .onAppear {
            if controller.mode == .browse {
                searchFocused = true
            }
        }
        .onExitCommand {
            controller.handleEscape()
        }
    }

    // MARK: - Browse Mode

    private var browseContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(MonitorColor.mint)
                TextField(
                    "跳转服务器 / AI 会话标签 / 跨服分屏 / 代码片段…",
                    text: $controller.query
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .focused($searchFocused)
                .onSubmit {
                    let cmdHeld = NSApp.currentEvent?.modifierFlags.contains(.command) == true
                    controller.activateSelected(executeOverride: cmdHeld ? false : nil)
                }
                .onKeyPress(.upArrow) {
                    controller.moveSelection(by: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    controller.moveSelection(by: 1)
                    return .handled
                }

                if !controller.query.isEmpty {
                    Button {
                        controller.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(MonitorColor.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索词")
                }

                Button {
                    controller.enterCreateSnippetMode()
                } label: {
                    Label("新建片段", systemImage: "plus")
                        .font(.system(size: 10.5, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(MonitorColor.line.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("新建参数化代码片段 / Runbook")
            }
            .padding(.horizontal, 14)
            .frame(height: 46)

            Divider().overlay(MonitorColor.line)

            if controller.filteredItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(MonitorColor.secondary)
                    Text("没有匹配的命令、标签页或代码片段")
                        .font(.system(size: 12))
                        .foregroundStyle(MonitorColor.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(controller.filteredItems.enumerated()), id: \.element.id) { idx, item in
                                paletteRow(item, index: idx, isSelected: idx == controller.selectedIndex)
                                    .id(idx)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                    .onChange(of: controller.selectedIndex) { _, target in
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }

            Divider().overlay(MonitorColor.line)

            HStack(spacing: 12) {
                footerHint("↑↓", "选择")
                footerHint("⏎", "执行 / 跳转")
                footerHint("⌘⏎", "仅插入命令")
                footerHint("Esc", "关闭")
                Spacer(minLength: 0)
                Text("\(controller.filteredItems.count) 项")
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
        }
    }

    private func paletteRow(_ item: TerminalPaletteItem, index: Int, isSelected: Bool) -> some View {
        let accent = item.isAlertTint ? TerminalActivityPalette.warmAmber : MonitorColor.mint
        return HStack(spacing: 10) {
            Image(systemName: item.icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(item.isAlertTint ? TerminalActivityPalette.warmAmber : (isSelected ? MonitorColor.mint : MonitorColor.secondary))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .lineLimit(1)
                    Text(item.category.badgeTitle)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(item.isAlertTint ? TerminalActivityPalette.warmAmber : MonitorColor.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            (item.isAlertTint ? TerminalActivityPalette.warmAmber.opacity(0.16) : MonitorColor.line.opacity(0.75)),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let snippet = item.snippet, !snippet.isBuiltIn, isSelected {
                Button {
                    controller.deleteSnippet(snippet)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.copper)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("删除此自定义片段")
            }

            if let shortcut = item.shortcutHint {
                Text(shortcut)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(item.isAlertTint ? TerminalActivityPalette.warmAmber : MonitorColor.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(MonitorColor.line.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isSelected ? accent.opacity(0.15) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture {
            controller.selectedIndex = index
            let cmdHeld = NSApp.currentEvent?.modifierFlags.contains(.command) == true
            controller.activateItem(item, executeOverride: cmdHeld ? false : nil)
        }
    }

    // MARK: - Parameterized Variable Prompt (`{{variable}}`)

    private func variablePromptContent(_ snippet: TerminalSnippet) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button {
                    controller.mode = .browse
                } label: {
                    Label("返回", systemImage: "chevron.left")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                Text("填写模板变量 · \(snippet.title)")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer()
            }

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(snippet.variables) { variable in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("{{\(variable.name)}}" + (variable.defaultValue.isEmpty ? "" : "（默认：\(variable.defaultValue)）"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(MonitorColor.secondary)
                            TextField(
                                variable.defaultValue.isEmpty ? "输入 \(variable.name)" : variable.defaultValue,
                                text: Binding(
                                    get: { controller.variableValues[variable.name] ?? "" },
                                    set: { controller.variableValues[variable.name] = $0 }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .focused($focusedVariableName, equals: variable.name)
                            .onSubmit {
                                controller.confirmVariablePrompt()
                            }
                        }
                    }

                    Toggle("对参数值自动添加 Shell 单引号转义", isOn: $controller.quoteVariableValues)
                        .font(.system(size: 11))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("实时生成预览")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(MonitorColor.secondary)
                        Text(controller.renderedPreviewForPrompt)
                            .font(.system(size: 11.5, design: .monospaced))
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(MonitorColor.line.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                            .textSelection(.enabled)
                    }
                }
            }

            HStack {
                Spacer()
                Button("仅插入到终端") {
                    controller.confirmVariablePrompt(executeOverride: false)
                }
                .buttonStyle(.bordered)
                Button("立即执行 ⏎") {
                    controller.confirmVariablePrompt(executeOverride: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
            }
        }
        .padding(16)
    }

    // MARK: - Create Snippet Form

    private var createSnippetContent: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Button {
                    controller.mode = .browse
                } label: {
                    Label("返回", systemImage: "chevron.left")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                Text("新建参数化代码片段 / Runbook")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
            }

            TextField("片段标题（如：查看指定容器日志）", text: $controller.draftTitle)
                .textFieldStyle(.roundedBorder)
                .focused($createTitleFocused)

            TextField("分类（如：Docker / Kubernetes / 常用运维）", text: $controller.draftCategory)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 4) {
                Text("命令模板（支持 {{var}} 或 {{var:默认值}}）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MonitorColor.secondary)
                TextField("例如：docker logs -f --tail {{lines:200}} {{container}}", text: $controller.draftCommand)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            HStack(spacing: 16) {
                Toggle("选择后自动回车执行", isOn: $controller.draftAutoExecute)
                    .font(.system(size: 11))
                if controller.context.activeSession != nil {
                    Toggle("仅在当前服务器显示", isOn: $controller.draftScopeCurrentServerOnly)
                        .font(.system(size: 11))
                }
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("保存") {
                    _ = controller.saveDraftSnippet(andRun: false)
                }
                .buttonStyle(.bordered)
                .disabled(controller.draftCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("保存并执行") {
                    _ = controller.saveDraftSnippet(andRun: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .disabled(controller.draftCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private func footerHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(MonitorColor.line.opacity(0.8), in: RoundedRectangle(cornerRadius: 3))
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(MonitorColor.secondary)
        }
    }
}
