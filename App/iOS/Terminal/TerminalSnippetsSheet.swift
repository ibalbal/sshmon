import SwiftUI
import UIKit

/// Live Snippets & Parameterized Runbooks Sheet for iOS/iPadOS Terminal.
struct TerminalSnippetsSheet: View {
    @Environment(\.dismiss) private var dismiss

    @Bindable var vault: MobileSnippetVault = .shared
    var initialParameterEntry: MobileSnippetEntry?
    let onRunCommand: (String, Bool) -> Void

    @State private var searchQuery: String = ""
    @State private var showingCreator: Bool = false
    @State private var newTitle: String = ""
    @State private var newTemplate: String = ""
    @State private var newCategory: String = "常用运维"
    @State private var newAutoExecute: Bool = true

    @State private var activeParamEntry: MobileSnippetEntry?
    @State private var paramValues: [String: String] = [:]

    private var filteredSnippets: [MobileSnippetEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return vault.snippets }
        return vault.snippets.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || $0.commandTemplate.localizedCaseInsensitiveContains(q)
                || $0.category.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let entry = activeParamEntry {
                    parameterFillSection(for: entry)
                }

                if showingCreator {
                    creatorSection
                }

                Section("指令库 (\(filteredSnippets.count))") {
                    ForEach(filteredSnippets) { snippet in
                        Button {
                            selectSnippet(snippet)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(snippet.title)
                                        .font(MobileType.subheadlineStrong)
                                        .foregroundStyle(MobilePalette.text)
                                    if snippet.requiresVariableInput {
                                        Text("参数模板")
                                            .font(MobileType.monoMicro)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(MobilePalette.accentText.opacity(0.16), in: Capsule())
                                            .foregroundStyle(MobilePalette.accentText)
                                    }
                                    Spacer()
                                    Text(snippet.category)
                                        .font(MobileType.caption)
                                        .foregroundStyle(MobilePalette.muted)
                                }
                                Text(snippet.commandTemplate)
                                    .font(MobileType.monoCaption)
                                    .foregroundStyle(MobilePalette.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 3)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                vault.delete(id: snippet.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchQuery, prompt: "搜索指令或 {{变量}} 模板")
            .navigationTitle("快捷指令与 Runbooks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingCreator.toggle()
                    } label: {
                        Image(systemName: showingCreator ? "minus.circle" : "plus")
                    }
                    .accessibilityLabel("新建指令片段")
                }
            }
            .onAppear {
                if let initial = initialParameterEntry {
                    prepareParameterInputs(for: initial)
                }
            }
        }
    }

    @ViewBuilder
    private func parameterFillSection(for entry: MobileSnippetEntry) -> some View {
        Section("填写模板参数 · \(entry.title)") {
            ForEach(entry.variables) { variable in
                HStack {
                    Text(variable.name)
                        .font(MobileType.monoCaptionStrong)
                        .foregroundStyle(MobilePalette.accentText)
                        .frame(minWidth: 80, alignment: .leading)
                    TextField(
                        variable.defaultValue.isEmpty ? "输入 \(variable.name)" : variable.defaultValue,
                        text: Binding(
                            get: { paramValues[variable.name] ?? variable.defaultValue },
                            set: { paramValues[variable.name] = $0 }
                        )
                    )
                    .font(MobileType.monoCaption)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
            }

            let rendered = entry.render(values: paramValues)
            Text(rendered)
                .font(MobileType.monoCaption)
                .foregroundStyle(MobilePalette.pulse)
                .padding(.vertical, 4)

            HStack(spacing: 10) {
                Button("取消") {
                    activeParamEntry = nil
                }
                .foregroundStyle(MobilePalette.secondary)

                Spacer()

                Button("仅填入命令行") {
                    onRunCommand(rendered, false)
                    dismiss()
                }
                .font(MobileType.footnoteStrong)

                Button("立即执行") {
                    onRunCommand(rendered, true)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var creatorSection: some View {
        Section("新建快捷指令（支持 {{port:8080}} 参数占位符）") {
            TextField("标题（如：重启 Nginx）", text: $newTitle)
            TextField("命令模板（如：systemctl restart {{service:nginx}}）", text: $newTemplate)
                .font(MobileType.monoCaption)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Toggle("选择后自动回车执行", isOn: $newAutoExecute)
            Button("保存到指令库") {
                guard !newTitle.trimmingCharacters(in: .whitespaces).isEmpty,
                      !newTemplate.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                vault.add(
                    title: newTitle,
                    commandTemplate: newTemplate,
                    category: newCategory,
                    autoExecute: newAutoExecute
                )
                newTitle = ""
                newTemplate = ""
                showingCreator = false
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
            .font(MobileType.footnoteStrong)
        }
    }

    private func selectSnippet(_ snippet: MobileSnippetEntry) {
        if snippet.requiresVariableInput {
            prepareParameterInputs(for: snippet)
        } else {
            onRunCommand(snippet.commandTemplate, snippet.autoExecute)
            dismiss()
        }
    }

    private func prepareParameterInputs(for snippet: MobileSnippetEntry) {
        var initial: [String: String] = [:]
        for v in snippet.variables {
            initial[v.name] = v.defaultValue
        }
        paramValues = initial
        activeParamEntry = snippet
    }
}
