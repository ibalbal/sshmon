# P2-06A / 06B 交付审查（只读，新会话）

两个 agy 并行交付：06A 在 `/Users/y/data/ios/sshmon-wt/p2-06a`（卡 主仓库 `docs/refactor/dispatch/P2-06A-agy.md`，报告该 worktree `docs/refactor/phase-2-evidence/p2-06a.md`），06B 在 `/Users/y/data/ios/sshmon-wt/p2-06b`（卡 `P2-06B-agy.md`，报告 `p2-06b.md`）。两者基线 = 分支 `refactor/p2-06` 提交 48e16d9（06-0 公共基线）。归属方案见 `docs/refactor/dispatch/P2-06AB-draft-codex.last.md`。

## Claude 已读代码发现（请核实并纳入结论）
- 06B·P1 补丁：`App/iOS/Stores/TerminalStore+Appearance.swift` 用 `objc_setAssociatedObject` 把外观 Store 挂到 `TerminalStore`（因 `TerminalStore.swift` 归 06A 无法加存储属性——这是 Claude 归属划分造成的）；另有全局 `MobileTerminalAppearanceAssembly.productionStore` 单例、`isPreviewProcess` 环境变量分支、`MobileAppModel(autoBootstrap:)` 驱动的 `resolveStore` 回退；`MobileTerminalSessionController` 的 `appearanceStore` 可选并带 `?? defaultBaseFontSize` 回退与 `isolatedAppearanceHandle` 保活。Claude 拟定结构修复：06A 合入后，`TerminalStore` 持有注入的 `appearanceStore` 存储属性，唯一组合根在 `MobileAppModel`（生产 `.standard`，Demo/Preview/测试由调用方注入隔离实例），控制器的 store 改为必需参数；删除关联对象、全局单例、环境变量分支、可选回退。
- 06A·P1 补丁：`TerminalStore.sessions` 的 `didSet` + `isMutatingSessions` 标志 + `performSessionMutation` + `reconcileSplitTreeWithSessions()` 只为兼容 Preview / Demo 直接赋值 `sessions`（`TerminalPreviews.swift:36,69`、`SSHMonIOSApp.swift:165`）。拟修：`sessions` 改 `private(set)`，Preview/Demo 走所有者注册 API，删除 didSet/标志/reconcile。
- 06A·疑问：`isDispatchingBroadcast` 重入标志、`isBroadcastInputEnabled` 的 `didSet` 自我回退 + `syncBroadcastAvailability()`——是否应改为「有效广播 = 开关 && canBroadcastInput」的派生值，并让广播写入走不会再次触发广播回调的路径。

## 请回答（中文，1 页内）
1. 上述各条是否成立、等级（P0 安全/数据错给，P1 用户可见功能失败或打补丁结构，P2 理论/维护），以及 Claude 拟定修复是否正确、是否会漏/重新引入问题。
2. 对照两张卡的实现要求与 RED 清单（06A A1–A8、06B 全部）：其他 P0/P1，重点 iPad 伴随模式、分屏上限、焦点/关闭目标、广播误投、外观唯一来源、临时缩放与动态字体、主题、旧键删除、零假按钮。
3. 是否残留其他补丁式写法（豁免标志、调用点修复、新旧并存、吞错、测试特例）。
结论分别给 06A / 06B：APPROVE 或 REJECT（返工清单）。只读、不运行 git、只读改动片段、省额度。
