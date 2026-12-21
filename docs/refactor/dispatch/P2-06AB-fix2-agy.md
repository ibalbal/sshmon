## P2-06A+B · 微修 fix2（agy，单进程；返工轮后的微修，不扩范围）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据：`docs/refactor/dispatch/P2-06AB-fix-review-codex.last.md`。只在 `/Users/y/data/ios/sshmon-wt/p2-06b` 工作（未提交改动保持，在其上修改）；模拟器同上轮（iPad Air 11-inch M2 / iPhone 16）。

### Claude 裁定
**不变量**：树焦点（`TerminalStore.activeSession`）与 UIKit 第一响应者始终指向同一会话；终端区域内除 `TerminalFirstResponderCoordinator` 外，任何代码不直接调用 `becomeFirstResponder()` / `resignFirstResponder()`。

1. **（阻断）搜索栏关闭**：`TerminalSessionPage.swift:53–60` 不再直接 `becomeFirstResponder()`。产品行为：用户在窗格 X 的搜索栏点关闭，是在操作 X → 经协调器单一入口（例如 `activate(_ session:)`：先 `store.focusSession(id:)`，再按既有 claim/defer 取得响应者）把树焦点与输入一起交给 X。
2. **键盘显隐**：`TerminalTabStrip.swift:227–230` 改调协调器入口（例如 `toggleKeyboard()`，只作用于 `activeSession`）。
3. 协调器参数改为**必需**：`TerminalSessionPage` 与 `MobileTerminalRepresentable` 的 `responderCoordinator` 去掉 `? = nil`，测试显式构造协调器；`TerminalHostContainerView` 内部弱引用可保持可选。
4. 隔离外观域创建收敛到**一个 throwing 实现**（删除重复逻辑的另一个）；Preview / Demo 便利入口显式处理失败（不得 `try?` 静默）。
5. `TerminalStore.wireSession` 收为 `private`。
6. `+TerminalSplitTests.swift:87–94` 的 `waitUntilConnected` 加超时与终止状态（失败 / 关闭）处理，超时抛错。

### 只能修改
`App/iOS/Terminal/MobileFullScreenTerminalView.swift`（协调器）、`TerminalSessionPage.swift`、`TerminalRepresentable.swift`、`TerminalTabStrip.swift`、`TerminalSplitWorkspaceView.swift`（仅传参）、`App/iOS/Stores/TerminalStore.swift`（仅 5）、`App/iOS/Stores/TerminalStore+Appearance.swift`（仅 4）、为 4 迁移的 Preview / Demo 调用处、`App/iOS/Testing/` 下 06 两个测试文件。

### 验证与交付
先 RED：双屏 A、B，A 打开搜索栏 → 焦点切 B → 关闭 A 的搜索栏，断言 `activeSession`、第一响应者与真实输入目标（`ForwardingInputSpy` 或等价）三者一致；当前代码应失败。再 GREEN 双模拟器全绿；`grep -rnE 'becomeFirstResponder\(\)|resignFirstResponder\(\)' App/iOS/Terminal App/iOS/Stores` 只命中协调器；`check-unwired-hooks.sh`、`check-apple-standards.sh` PASS。报告追加到 `docs/refactor/phase-2-evidence/p2-06ab-fix.md` 的「fix2」节（含 §4 自查）后停止。不读 `.git`、不运行 git。
