import Foundation
import SSHMonCore

extension TerminalCommandPaletteController {
    func appendCopilotActionItems(into items: inout [TerminalPaletteItem]) {
        guard let model = context.model else { return }

        items.append(
            TerminalPaletteItem(
                id: "action.copilot.toggle",
                category: .action,
                title: "召唤灵魂副驾指令栏…",
                subtitle: "端侧本地模型：自然语言转命令、高危风险预检与软件动作执行（零云端上传）",
                icon: "cpu",
                shortcutHint: "⇧⌘L",
                searchKeywords: "copilot soul ai local nl2cmd risk action 灵魂 副驾 本地 命令 风险",
                perform: { [weak self, weak model, weak owner = context.workbench] _ in
                    self?.dismiss()
                    model?.toggleWorkbenchCopilotBar(mode: .commandAndAction, in: owner)
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.copilot.explain",
                category: .action,
                title: "灵魂副驾：诊断最近一条报错命令",
                subtitle: "分析最近非零退出命令的根因并生成可一键填入的修复命令",
                icon: "wrench.and.screwdriver",
                searchKeywords: "copilot explain error fix 灵魂 副驾 报错 排障 诊断 修复",
                perform: { [weak self, weak model, weak owner = context.workbench] _ in
                    self?.dismiss()
                    model?.toggleWorkbenchCopilotBar(mode: .explain, autoSubmit: true, in: owner)
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.copilot.translate",
                category: .action,
                title: "灵魂副驾：翻译最近终端 / AI 输出",
                subtitle: "端侧中英互译，原样保留代码块、命令参数、路径与错误码",
                icon: "character.bubble",
                searchKeywords: "copilot translate english chinese 灵魂 副驾 翻译 英译中",
                perform: { [weak self, weak model, weak owner = context.workbench] _ in
                    self?.dismiss()
                    model?.toggleWorkbenchCopilotBar(mode: .translate, autoSubmit: true, in: owner)
                }
            )
        )

        items.append(
            TerminalPaletteItem(
                id: "action.copilot.summarize",
                category: .action,
                title: "灵魂副驾：提炼最近长输出摘要",
                subtitle: "将长构建或巡检日志压缩为不超过 5 行关键结论，不编造数字或路径",
                icon: "text.quote",
                searchKeywords: "copilot summarize digest log 灵魂 副驾 摘要 总结 日志",
                perform: { [weak self, weak model, weak owner = context.workbench] _ in
                    self?.dismiss()
                    model?.toggleWorkbenchCopilotBar(mode: .summarize, autoSubmit: true, in: owner)
                }
            )
        )
    }
}
