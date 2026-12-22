## 06C-C · 返工 1（agy，worktree `sshmon-wt/p2-06c-c`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md` 全文，包括末尾新增的两条硬规则。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不要读 `.git`，不要运行 git。HEAD 的旧文件放在 `.parity-head/` 下。模拟器只用 iPad Pro M4 `712D2D73-BD69-4766-AFB3-BB85E8B2B52F`。

Codex 审出 3 个 P0、4 个 P1。Claude 核实后全部采纳，分两批处理：
- 涉及「确认绑定目标」的两项（P0-2 结束进程、P0-3 批注发送），要等 Core 接口卡 `cards/P2-0506-confirm-target.md` 合入后再迁移，本轮**不做**；
- 其余各项本轮完成。

### 本轮完成
1. **未确认退出时不能删除恢复记录**（P0，`TerminalSessionStatePresentation.swift:147–149、181`、`TerminalSessionPage.swift:359–364`）
   - 现状：历史只读和所有 `.ended` 状态都直接调用 `forget(false)`，宿主退出还没确认时，再关一次也会删除恢复记录。
   - 修法：关闭按 §13.8.2 与裁定 D 处理，宿主确认退出才删除记录；未确认时保留恢复记录，并给出提示。「只删历史」是另一个明确的入口，默认按钮不是破坏性操作。
2. **离线未打开的行**（P1，`TerminalRecoveryPolicyModels.swift:130–135、202–205`、`TerminalRecoveryActionModifiers.swift:23–26、115–116`）
   - 现状：这一行没有只读入口，同档又被去重掉了，而且「忘记」里还提供结束进程。
   - 修法：
     - 提示语说「仍可只读查看上次画面」，那这一行就必须能点开只读历史，并显示箭头；
     - 去重规则不能把唯一的入口吞掉；
     - 对端离线时，「忘记」只提供「只删历史」，不提供结束进程，因为此时无法确认。
3. **延迟附着的触发条件**（P1，`TerminalSplitWorkspaceView.swift:183–189`、`TerminalSessionPage.swift:149–152`）
   - 现状：用焦点代替了可见性，iPad 上可见但没有焦点的窗格不会触发延迟附着。
   - 修法：以窗格可见为触发条件。
4. **行为对照表 + 补回丢失的功能**（P1，`TerminalTabStrip.swift:451–471`、`CockpitTerminalsView.swift:143–148`）
   - 补回标签重命名和终端列表上的额度徽标。
   - 按新规则，把本块全部旧文件逐条对照一遍，找出其他丢失的行为，全部补回，或者列出来请 Claude 裁定。

### 记录给 06C-D（本块不改）
⌘W 在 `TerminalStore.swift:449、468` 仍然直接 `stop()` 并移除标签。06C-D 集成时要接入本块的确认流程。在报告「留给其他块」一节写明。

每项都先写失败测试再修复，截图按需更新。在报告末尾追加「返工 1」和行为对照表，然后停止。
