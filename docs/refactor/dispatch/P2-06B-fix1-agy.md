## P2-06B · 返工 1（agy，唯一一轮；在已合入 06A 的基线上执行）

**先读主仓库 `docs/refactor/cards/AGY-CODE-RULES.md`**（有更好的做法按其 §0 说明后可采用），再读审查 `docs/refactor/dispatch/P2-06AB-review-codex.last.md`「06B 返工清单」与原卡 `P2-06B-agy.md`。只在 `/Users/y/data/ios/sshmon-wt/p2-06b` 工作（Claude 已把 06A 合入本 worktree）；模拟器仍用 iPad Air 11-inch (M2) 6A387E43-D49B-4E62-8676-5621EBED86DA 与 iPhone 16 7436860F-73B9-43C5-B03E-012154D958DA。

### 背景（Claude 的责任）
上一轮 `TerminalStore.swift` 划给了 06A，你无法给它加存储属性，于是用了关联对象 + 全局单例。本轮该文件对你开放（仅外观注入部分），按结构做。

### 要修的（Claude 已核对代码）
1. **P1 外观所有权**：唯一组合根在 `MobileAppModel`：生产用 `TerminalAppearanceStore(defaults: .standard)` 创建一次；Demo / Preview / 测试由调用方注入隔离实例（同一 Demo 工作区共享一个隔离实例）。`TerminalStore` 通过 init 持有不可变的 `appearanceStore`；`MobileTerminalSessionController` 的 store 改为**必需**参数。删除 `objc_setAssociatedObject` / `ObjectiveC` 导入、`MobileTerminalAppearanceAssembly.productionStore` 全局单例、`isPreviewProcess` 环境变量分支、`resolveStore` / `autoBootstrap` 驱动的回退、可选 store 与 `?? defaultBaseFontSize`、`isolatedAppearanceHandle` 保活、动态重绑与 `appearanceObservationGeneration` 机制。隔离域创建失败不得回退 `UserDefaults()`（抛错或前置条件）。
2. **P1 动态字号边界丢失偏移**：`MobileTerminalSessionController.swift:177–184` 在显示被封顶时把偏移重算为 0（基础 13、临时 +2、切 AX5 封顶 24、再放大 → 恢复后变 13）。显示无实际变化时保留偏移；边界反馈独立处理。补 B4–B6 交叉测试。
3. **P1 外观同步路径重复**：`TerminalSessionPage.swift:210–219`、`TerminalRepresentable.swift:40–60`、`TerminalStore+Appearance.swift:265–274,352–364` 同时驱动外观，另有仅应用主题的路径、缓存与取消任务。统一为一个环境同步所有者；保留 B7 迟到更新回归。
4. **P2 吞错**：`MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:25,38` 的 `try?` 改为抛错并验证证据。

### 只能修改
原卡 06B 白名单 + `Stores/TerminalStore.swift`（**仅** init 参数与 `appearanceStore` 存储属性及其向会话的传递；不得改分屏 / 选择 / 广播逻辑）+ 调用 `MobileAppModel(...)` / `TerminalStore(...)` / 控制器构造的 Preview、Demo、测试文件（仅迁移为显式注入）。

### 验证与交付
先 RED（偏移封顶交叉、重复同步、注入后所有会话共享同一 store、Demo 隔离）后 GREEN；两台模拟器验证套件全绿（含 06A 的测试）；`check-unwired-hooks.sh`、`check-apple-standards.sh` PASS；`rg -n 'objc_setAssociatedObject|productionStore|isPreviewProcess|XCODE_RUNNING_FOR_PREVIEWS|autoBootstrap|isolatedAppearanceHandle|appearanceObservationGeneration' App/iOS` 零命中（若 `autoBootstrap` 仍承担与外观无关的职责，报告说明）。报告追加到 `docs/refactor/phase-2-evidence/p2-06b.md`「fix1」节（含 AGY-CODE-RULES §4 自查）后停止。不读 `.git`、不运行 git。
