## P2-05B · macOS 终端外观统一到 TerminalAppearanceStore

你是 AirTTY 重构执行代理 agy。在独立 worktree `/Users/y/data/ios/sshmon-wt/p2-05b`（分支 `refactor/p2-05b`）工作；主工作区只读。

### 0. 唯一目标
macOS 远端会话、本机会话、分屏伴随窗格、设置与菜单的**共享终端外观偏好**全部读写同一个 `SSHMonCore.TerminalAppearanceStore`（契约 `docs/refactor/cards/P2-00-interface.md` §7，P2-02a 已实现），删除 App 内重复的偏好存储与跨会话传播逻辑。不切换渲染器，不接入 `TerminalSessionCore`，不改连接。

### 1. 先读
`docs/refactor/PLAN.md` 执行总则；`TASKS.md`、`cards/ACTIVE.md`；契约 §7；`dispatch/P2-0506-plan-codex.last.md` 第 1.1 节、2.2「05B 的边界」、4.2-F；`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift` 与其测试；`.claude/skills/apple-design/SKILL.md`。

### 2. 范围
**归 Store（全局，唯一来源）**：字体族、字号（全局值）、行高倍数、明暗主题 ID、连字、光标样式、视觉铃、OSC 52 策略、scrollback、`scrollToBottomOnInput`。
**留在平台（不进 Store）**：单会话临时缩放（⌘+ / ⌘−，`changeFont(by:)` / `resetFont()` 只影响本会话并以 Store 字号为基准）；Option-as-Meta、鼠标报告、右键鼠标报告、复制即选、多行粘贴确认（沿用现有归属与键）；Metal 渲染开关（05C 随渲染切换删除，本卡不动）。
**属于连接 / 主机设置（不进 Store，不动）**：`PersistentSessionMode`、Shell 集成自动注入。

### 3. 允许修改
- `App/macOS/Terminal/TerminalView/SSHTerminalAppearance.swift`（删除被 Store 取代的 preferred*/savePreferred* 与键常量；保留主题定义与平台归属项）
- `App/macOS/Terminal/Session/SSHTerminalSession+Appearance.swift`、`SSHTerminalSession.swift` 中外观注入 / `syncSharedPreferences` 相关部分、`SSHTerminalSession+InputAndPaste.swift` 中外观读取处
- `App/macOS/Workbench/LocalPTYSession.swift` 的外观部分（`configureTerminalView`、`selectTheme`、`selectFontFamily`、`applyFontSize`、`setFontLigaturesEnabled` 等；不得改进程 / fork / IO）
- `TerminalSplitContainer.swift` / 分屏伴随创建处中仅为外观传播的代码
- App 级装配：单一 `TerminalAppearanceStore` 实例的创建与注入点（`AppModel` 或现有依赖装配处）
- 读取外观的设置页面、菜单命令、Workbench 调用方（只改数据来源，不改界面与文案）
- 对应测试（含 `TerminalArchitectureUpgradeTests.swift` 中外观断言）与新增 `App/Tests/SSHMonAppTests/TerminalAppearanceStoreMigrationTests.swift`
**禁止**：`mesh/**`、`Packages/**`（Store 已冻结；若缺能力写「质询」停下）、`App/iOS/**`、连接 / 认证 / 进程代码、渲染器与 Metal 选择、新增设置项或页面。

### 4. 实现要求
1. **唯一来源**：全 App 一个 Store 实例；会话通过注入取得，不自行 `UserDefaults` 读写这些偏好；任一窗口修改后所有会话（含本机、分屏伴随、新开）一致生效，由 Store 的 Observation 驱动，删除 `syncSharedPreferences` 一类的手工广播 / 通知传播。
2. **临时缩放**：会话层只存相对 Store 字号的偏移或本会话覆盖值；Store 字号变化时未缩放的会话跟随，已缩放的会话保持相对关系（写清并测试）；`resetFont()` 回到 Store 值。
3. **主题**：现有设置若只有单一主题选择，按现有用户可见行为映射到 `themeIDLight` / `themeIDDark`，不得新增界面；若映射会改变用户可见行为，写「质询」停在该项。
4. **旧键**：被取代的 UserDefaults 键直接删除，不迁移（无已发布用户，契约 §7）。
5. **Demo**：Demo 会话使用独立的内存 Store（`UserDefaults(suiteName:)` 临时域或等价），不得写用户偏好。
6. **不改外观效果**：同一组偏好下迁移前后像素级一致（截图对照）。

### 5. 必须删除
被 Store 取代的 `SSHTerminalAppearance.preferredScrollbackLimit / savePreferredScrollbackLimit / preferredFontLigaturesEnabled / save… / preferredVisualBellEnabled / save… / preferredOSC52Policy / save… / preferredAllowOSC52Clipboard / save… / preferredFontSize / save… / preferredTheme / save… / preferredFontFamily / save…` 及对应键常量；`syncSharedPreferences()` 与其触发点；`LocalPTYSession` 中重复的外观持久化。结果中列出最终删除符号清单与 `git grep` 零命中证据（含测试）。

### 6. 并行（≤3 子 agent，文件唯一归属）
主 agent：Store 装配与注入、`SSHTerminalAppearance.swift`、门禁与结果。子 agent A：`SSHTerminalSession*` 外观与分屏传播。子 agent B：`LocalPTYSession.swift` 外观、设置 / 菜单 / Workbench 调用方。子 agent C：测试（先写 RED）。开始前在 progress 中写明每个文件唯一编辑者。

### 7. 验收
| 编号 | 项 | 通过条件 |
|---|---|---|
| B1 | 唯一来源 | 生产代码中上述偏好零处直接 UserDefaults 读写（`git grep` 证据） |
| B2 | 全局一致 | 两个远端 + 一个本机 + 一个分屏伴随，改字体 / 字号 / 主题 / 连字 / 视觉铃 / OSC52 / scrollback 后全部一致生效；新开会话读到新值 |
| B3 | 临时缩放 | ⌘+ 只影响当前会话；Store 字号变化时语义按 4.2；⌘0 回 Store 值 |
| B4 | 平台归属项 | Option-as-Meta 等五项行为与键不变 |
| B5 | 主机设置 | PersistentSessionMode、Shell 集成注入不受影响 |
| B6 | Demo 隔离 | Demo 改外观不写用户 Store |
| B7 | 视觉 | 迁移前后同偏好截图一致（远端、本机、分屏、明 / 暗） |
| B8 | 范围 | 0.1：Store 字号 10–22（Mac 最小 10 pt），越界按 Store 规则限定 |
| B9 | 删除 | 第 5 节符号零命中 |

### 8. 命令
`swift test --package-path Packages/SSHMonKit --scratch-path .build/p2-05b-spm --filter TerminalAppearanceStore`；`./scripts/test-all.sh --only app`（开发期）；`./scripts/check-unwired-hooks.sh`；最终 `./scripts/test-all.sh` direct **PASS**（不设外部夹具）。

### 9. 交付
`docs/refactor/cards/P2-05B.progress.md`、`P2-05B.result.md`；证据 `docs/refactor/phase-2-evidence/p2-05b/`（tests.txt、deletion-audit.txt、test-all-summary.txt、before/、after/ 截图）。列出每个 agent 修改的文件、未完成项与质询。完成后标记待审，不得自行标记通过。

### 执行约束
只用 Gemini 4 Neon (XHigh)；不要 monitor；最多 3 个子 agent；不 commit、不 push、不建分支；不修改系统网络配置；不上传；遇弹窗或锁屏只记录不等待；规格缺口写「质询」并停在该项。另有 agy 在 `sshmon-wt/p2-09`、`sshmon-wt/p2-02b1b-ii` 工作，互不相干。
