## P2-06A+B · 合并返工（agy，单进程；06A 与 06B 已在本 worktree 合并）

**先读主仓库 `docs/refactor/cards/AGY-CODE-RULES.md`**（有更好的做法按 §0 说明后可采用）。再读：06B 返工卡 `docs/refactor/dispatch/P2-06B-fix1-agy.md`（四项全部适用）、06A 复审 `docs/refactor/dispatch/P2-06A-rereview-codex.last.md`、原卡 `P2-06A-agy.md` / `P2-06B-agy.md`。只在 `/Users/y/data/ios/sshmon-wt/p2-06b` 工作（已含 06A fix1 与 06B 第一轮，提交 e0e4839）；模拟器 iPad Air 11-inch (M2) 6A387E43-D49B-4E62-8676-5621EBED86DA 与 iPhone 16 7436860F-73B9-43C5-B03E-012154D958DA。

### 为什么合并（Claude 的责任）
两卡并行时文件按卡划分，但第一响应者（06A）与外观同步（06B）都必须改 `TerminalRepresentable.swift`，外观注入（06B）必须改 `TerminalStore.swift`（06A）。分开改只会再产生绕行写法。本轮一个进程拥有下面全部文件，按所有者一次做对。

### 要做的
**A. 06B 四项**（见 06B 返工卡）：`MobileAppModel` 唯一组合根 + `TerminalStore` 持有注入的不可变 `appearanceStore` + 控制器 store 必需参数，删除关联对象 / 全局单例 / `isPreviewProcess` / `resolveStore` 回退 / 可选回退 / 保活句柄 / 重绑与观察代次；封顶时保留临时偏移；外观同步统一为一个环境同步所有者；测试 `try?` 改抛错。
**B. 06A 剩余三项**：
1. **右侧打开**：`TerminalTabStrip.swift:61–65,385–388` + `TerminalStore.swift:229–245`——已在可见双屏中的叶不显示「置于右侧分屏」，或真正执行位置交换（二选一，报告说明）；补行为回归。
2. **第一响应者唯一所有者**：真实终端宿主（`TerminalRepresentable` / 其 container）在挂载完成时直接通知 `TerminalFirstResponderCoordinator`，由协调器决定；删除 `TerminalRepresentable.swift:32–40` 的截图豁免与无条件异步 `becomeFirstResponder()`、旁挂的 `TerminalPaneResponderMountObserver`、延迟重试路径。
3. **A7 真实伴随操作**：至少一次可观察结果（例如 Diff 操作写入指定终端、SFTP 导航改变目录、监控内容匹配当前主机），可用本地夹具。
**C. 合并后一致性**：A8（`+TerminalSplitTests.swift:487–490`）改为临时缩放**会话隔离**断言；`TerminalSplitWorkspaceView` 渲染改为消费 Store 的 `displayedLayout`，几何回调只提交尺寸（消除视图几何与 Store 的第二份状态）。

### 只能修改
`App/iOS/` 下：`Stores/TerminalStore.swift`、`Stores/TerminalStore+Appearance.swift`、`MobileAppModel.swift`、`MobileTerminalSessionController.swift`、`MobileTerminalSessionController+BridgeAndPreview.swift`、`Terminal/` 下 `TerminalRepresentable.swift`、`TerminalSessionPage.swift`、`TerminalTabStrip.swift`、`TerminalSplitWorkspaceView.swift`、`MobileFullScreenTerminalView.swift`、`TerminalPreviews.swift`、设置页两文件（`MobileSettingsView.swift`、`Settings/MobileSettingsDisplayTerminalCard.swift`）、`SSHMonIOSApp.swift`（仅 Demo 注入）、`Testing/` 下验证套件主文件与 06A/06B 两个测试文件、为显式注入需要迁移的 Preview 调用处。`Packages/**`（含 `TerminalSplitTree` 原生 `replaceLeaf`）不在本轮，Claude 另行处理。

### 验证与交付
先 RED（右侧打开反例、宿主旧路径抢焦点反例、封顶偏移交叉、重复外观同步、A7 真实操作、A8 隔离）后 GREEN；两台模拟器验证套件全绿；`check-unwired-hooks.sh`、`check-apple-standards.sh` PASS；06B 返工卡的 `rg` 清单与 06A 删除符号零命中（无 `rg` 时用等价 `grep -rnE` 并说明）。报告写到 `docs/refactor/phase-2-evidence/p2-06ab-fix.md`（含 AGY-CODE-RULES §4 自查）后停止。不读 `.git`、不运行 git。
