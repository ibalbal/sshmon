# P2-07 · 第一阶段（原型）结果

> 范围：只做原型与流程说明，不接线、不改生产代码行为。等待 Claude 与用户审批。

## 做了什么

1. 流程说明 `docs/refactor/design/jump-to-latest/FLOW.md`：新输出提示与计数节流、「回到最新」按钮（位置、`fade.quick` 显隐与中断、按下、点击后取消惯性 / 清零子行偏移 / 瞬时回底）、输入跟随开关矩阵、备用屏、设置开关位置与文案。每条对应契约 §5.3。另有与 iTerm2、Ghostty、Warp 的对比（未实测项已标注）、5 个待裁定问题，以及 apple-design 五维自查（Critical 0、High 0）。
2. SwiftUI 原型（假数据），5 个状态：`reading`（阅读中、无新输出）、`newOutput`（有新输出）、`pressed`（按下）、`alternateScreen`（vim，无提示）、`settings`（开关）。
3. 快照导出：macOS 用 App 测试导出，iPhone 用独立模拟器宿主导出。共 40 张 PNG = 2 个平台 × 5 个状态 × 浅色 / 深色 × 默认 / 大字号。

## 改动文件（全部新增，未修改任何现有文件）

- `App/Shared/InProcess/Prototypes/JumpToLatestPrototypeModel.swift`：状态枚举、`JumpToLatestHint`（从滚动状态派生的纯值）、假数据、文案、配色、尺寸
- `App/Shared/InProcess/Prototypes/JumpToLatestButton.swift`：胶囊、按钮样式、浮层（唯一的动画）
- `App/Shared/InProcess/Prototypes/JumpToLatestTerminalPane.swift`：终端画布 + 滚动条 + 按钮
- `App/Shared/InProcess/Prototypes/JumpToLatestPrototype.swift`：原型根视图（Mac 窗口 / iPhone 页面）
- `App/Shared/InProcess/Prototypes/JumpToLatestSettingsMock.swift`：Mac 终端设置菜单示意、iPhone 设置卡片示意
- `App/macOS/Prototypes/JumpToLatestPreviews.swift`、`App/iOS/Prototypes/JumpToLatestPreviews.swift`：`#Preview`
- `App/Tests/SSHMonAppTests/JumpToLatestPrototypeTests.swift`：提示派生 / 备用屏 / 回底 / 文案单测 + macOS 快照导出（设置 `TEST_RUNNER_AIRTTY_JUMP_TO_LATEST_PROTOTYPES` 时写文件，否则只渲染和校验）
- `App/Tests/Prototypes/JumpToLatestSnapshotHost.swift`、`App/Tests/Prototypes/JumpToLatestExportSnapshots.sh`：iPhone 快照宿主与导出脚本（原型只依赖 SwiftUI 和 `AirTTYConnectionPromptTypography.swift`，直接从源码编译，不需要预构建产物）
- `docs/refactor/design/jump-to-latest/FLOW.md` 与 40 张 PNG
- 本文件

所有 Swift 文件都在 262 行以内。删除符号：无（原型阶段）。

## 测试命令与结果

macOS（工作区自己的 `.build/`，临时数据根）：
```sh
TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)" \
TEST_RUNNER_AIRTTY_JUMP_TO_LATEST_PROTOTYPES="$PWD/docs/refactor/design/jump-to-latest" \
xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/XcodeDerivedData ... CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO \
  -only-testing:SSHMonAppTests/JumpToLatestPrototypeTests test
```
（完整脚本：`.build/p2-07-proto/run-mac.sh`，环境变量与 `scripts/test-all.sh` 的 `step_macos_app` 相同；日志 `.build/p2-07-proto/mac-run2.log`）
```
Test Case '-[SSHMonAppTests.JumpToLatestPrototypeTests testAlternateScreenNeverShowsHistoryHint]' passed
Test Case '-[SSHMonAppTests.JumpToLatestPrototypeTests testCopy]' passed
Test Case '-[SSHMonAppTests.JumpToLatestPrototypeTests testExportMacSnapshots]' passed (1.007 seconds)
Test Case '-[SSHMonAppTests.JumpToLatestPrototypeTests testHintFollowsScrollStateOnly]' passed
Test Case '-[SSHMonAppTests.JumpToLatestPrototypeTests testJumpClearsCountAndHidesHint]' passed
** TEST SUCCEEDED **
```

iPhone（已启动的 iPhone 16 Pro 模拟器，未新建设备，导出后卸载临时 App）：
```sh
App/Tests/Prototypes/JumpToLatestExportSnapshots.sh 61577E0B-FD4F-4F0E-90D7-AD44BC9A161E
# → iPhone snapshot export passed: 20 PNG renders.
```

其他：`scripts/check-unwired-hooks.sh` 退出码 0。未跑全量门禁（由 Claude 跑）。

## AGY-CODE-RULES 第 2 节自查

检查过的模式：关联对象、`static let shared` / `static var` 存状态（只有一个计算属性 `JumpToLatestPlatformStyle.current`，没有存储状态）、为单一场景加的布尔标志、按环境 / 进程类型分支、`didSet` 对账、可选依赖加回退、`try?` / 空 `catch`、暂态拼凑、`sleep` / `Task.yield` 证明顺序。均无命中。

需要说明的两处：
- `JumpToLatestTerminalPane.showsPressedStill`：用于把按下态冻结成静态图，只在原型图集使用。按下态的外观由 `JumpToLatestCapsule(isPressed:)` 这一个视图绘制，按钮样式和静态图共用它，没有第二套绘制。接线时这个参数随原型根视图一起删除。
- 快照测试只在设置环境变量时写文件：沿用 `WorkbenchWave2ScreenshotTests` 的做法；不设置时仍然渲染并校验全部 20 张。

## 未完成项与待裁定

- 未接线（按卡片要求，等审批）。
- Mac 悬停态没有出图（FLOW §2 已描述，接线时补上）。
- 竞品对比没有在本机实测，已在 FLOW §7 标注。
- 需要裁定的问题见 FLOW §6：① 无新输出时是否显示图标按钮（契约字面写「> 0 时显示」）；② 弹簧还是 `fade.quick`（派工说明与动效规范冲突，原型按规范做）；③ Mac 快捷键 ⌘End；④ Mac 开关放在工具栏菜单还是设置窗口；⑤ 计数节流由谁负责（建议由 Core 发布滚动状态时合并）。
