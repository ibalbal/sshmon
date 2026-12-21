## P2-06A · 返工 1（agy，唯一一轮）

**先读主仓库 `docs/refactor/cards/AGY-CODE-RULES.md`**（代码要求；有更好的做法按其 §0 说明后可采用），再读审查 `docs/refactor/dispatch/P2-06AB-review-codex.last.md`「06A 返工清单」与原卡 `P2-06A-agy.md`。只在 `/Users/y/data/ios/sshmon-wt/p2-06a` 工作；模拟器仍用 iPad Pro 11-inch (M4) 712D2D73-BD69-4766-AFB3-BB85E8B2B52F 与 iPhone 16 Pro 61577E0B-FD4F-4F0E-90D7-AD44BC9A161E。

### 要修的（Claude 已逐条核对代码）
1. **P0 广播误投 / 未审批的多窗格入口**：`TerminalTabStrip.swift:61–64` 让「在右侧打开」可连续拆到 8 叶，零宽窗格仍被 `TerminalStore.visibleTerminalSessions`（:100–103）当作可见并接收广播。恢复现有双终端 UI 语义（用户入口最多 2 个终端叶；8 叶只作为模型能力，新入口等原型审批）；广播与通知抑制统一依据**实际展示集合**（同一个所有者计算，宽度不足 / 隐藏 / 工作区未展示的叶子不在其中）。
2. **P1 会话同步补丁**：`sessions` 改 `private(set)`；由一个注册 API 统一完成去重、接线、登记与选择；Preview（`Terminal/TerminalPreviews.swift`）、Demo（`SSHMonIOSApp.swift`）、验证套件中的直接赋值全部迁移到该 API；删除 `didSet`、`isMutatingSessions`、`performSessionMutation`、`reconcileSplitTreeWithSessions`。
3. **P1 广播状态与重入**：删除 `isDispatchingBroadcast`（`sendData` 只入队，广播只由桥接回调触发）。广播授权绑定当前有效展示布局：布局失效、退出工作区、关闭工作区时清除；不能简单改成派生布尔（紧凑→常规不得自动恢复广播）。删除自我回退的 `didSet` 与 `syncBroadcastAvailability` 补丁式调用，改为所有者在布局变化处一次性处理。
4. **P1 焦点交接分散**：`MobileFullScreenTerminalView.swift:24–47,110–121`、`TerminalSplitWorkspaceView.swift:128–138` 多处异步抢第一响应者，并有截图模式豁免。由宿主统一管理第一响应者交接（含快捷键关闭后旧会话已移除的情况），删除截图豁免。
5. **P1 满树替换破坏拓扑**：`TerminalStore.swift:464–472` 兄弟为子树时改成了拆分叶子。替换叶子必须保持原拓扑与比例；补嵌套满树回归。
6. **证据补强**：A5 证明**输入**目标（不是 `feedText` 输出）；A6 断言实际发送次数；A7 证明伴随窗格可操作。

### 只能修改
原卡 06A 白名单 + `Terminal/TerminalPreviews.swift`（仅迁移到注册 API）+ 验证套件中直接赋值 `sessions` 的测试文件（仅迁移）。不得改 06B 的文件（控制器及其扩展、`TerminalStore+Appearance.swift`、`MobileAppModel.swift`、`TerminalSessionPage.swift`、`TerminalRepresentable.swift`、设置页、验证套件主文件）；若必须改，写质询。

### 验证与交付
先 RED（零宽 / 隐藏叶子广播、嵌套满树替换、快捷键关闭后焦点、A5/A6/A7 行为）后 GREEN；两台模拟器验证套件全绿；`check-unwired-hooks.sh`、`check-apple-standards.sh` PASS；删除符号 `rg` 零命中。报告追加到 `docs/refactor/phase-2-evidence/p2-06a.md`「fix1」节（含 AGY-CODE-RULES §4 自查）后停止。不读 `.git`、不运行 git。
