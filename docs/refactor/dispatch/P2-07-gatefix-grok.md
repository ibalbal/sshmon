# P2-07 门禁修复（Grok 执行）

**不要使用任何 MCP 工具、记忆工具、技能和子代理**，只用文件读写和 shell 命令。被拒绝的工具不要再试，直接继续手头的工作。

先读主仓库 `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`（违反即退回）。其中 §0 允许你采用比本卡更简单、更统一的做法：如果这样做，报告开头必须写明「卡片方案 / 我的方案 / 理由」。

工作区：`/Users/y/data/ios/sshmon-wt/p2-07-wire`（分支 refactor/p2-07-wire，已合入最新主线）。只改这个工作区。不运行 git，也不读取 `.git`。不读 `~/Library/Application Support/AirTTY` 和 `~/Library/Preferences`。所有命令（构建、测试）都在前台运行，等它们结束，不要在后台跑任何命令。报告写好之前不要结束。

## 背景
P2-07（滚动统一 +「回到最新」）首次跑全量门禁 `.build/test-all/20261224-102325-89888/summary.txt` 时失败了 4 个用例，都在 P2-07 自己改过的文件里。Claude 已读过 diff，给出的判断如下。每一条都要用结构性的修法，不要改断言去迁就现在的行为。

### F1 · 主菜单「视图」被改名，导致按标题查找菜单失败
`App/macOS/App/ApplicationDelegate+MainMenuBuilder.swift` 的 `buildViewMenu()` 把 `menuTr("视图")` 改成了 `copy.text("显示", "View")`。给这个菜单改名不在 P2-07 范围内，`MacOSOptimizationRegressionTests+SettingsAndMenu.swift:96` 按「视图」查找，找不到就失败了。改回 `menuTr("视图")`。新增的「回到最新 ⌘End」菜单项保留。

### F2 · 自造的中英文切换绕过了项目的本地化（结构性问题）
`App/Shared/InProcess/JumpToLatestButton.swift` 里的 `JumpToLatestCopy.text(_ zhHans:, _ en:)` 是自己写的语言判断：按 locale 判断是否中文，再二选一。项目已有本地化机制，macOS 用 `menuTr`、`Localizable.xcstrings`、`AirTTYConnectionText`，iOS 先查清它自己的做法。两套本地化同时存在，就是「同一份状态存两份」。
- 删除 `JumpToLatestCopy.text(_:_:)` 及按 locale 判断语言的逻辑。P2-07 新增的所有文案（回到最新、N 行新输出、⌘End 提示、打字时回到底部、说明文字）都改用目标平台现有的本地化机制，并补齐 String Catalog 里的条目，含复数形式（1 行 / N 行）。
- 迁移全部调用方：`ApplicationDelegate+MainMenuBuilder.swift`、`TerminalAppearanceMenuButton.swift`、`MobileSettingsDisplayTerminalCard.swift`、`JumpToLatestPrototypeTests.swift`，以及 Prototypes 目录下的预览。如果 `JumpToLatestCopy` 删掉后已无用处，就整个删掉。
- 先 `rg` 一遍，确认没有遗漏的调用方。

### F3 · iOS 设置卡片在 AX5 下高度超出上限
`App/iOS/Settings/MobileSettingsDisplayTerminalCard.swift` 新增了开关和说明文字，`MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:293` 在 AX5 字号下实测高度约 1011～1058，上限是 < 900。这组用例考的是「Dynamic Type AX5 封顶」。新加的文字用了 `.font(.footnote)` 这种不封顶的系统字体，同一卡片里其他元素都按 `dynamicTypeSize.isAccessibilitySize` 处理，并使用 `MobileType` 字体规范。
- 新增元素改用项目的字体规范和卡片已有的 AX 处理方式。说明文字的位置也按 Apple HIG 的设置项惯例：说明属于这一组设置，可以考虑放在卡片内、开关下方。
- **不要放宽测试上限。**如果按规范改完仍然超出，就停下来，在报告里写实测高度和原因，由 Claude 裁定。

### F4 · 滚动后标签芯片的观察者被触发
`ObservationAndActivitySnapshotTests.swift` 的 `testTerminalTabStateIsIsolatedFromViewportScrollAndLatencyUpdates` 被 P2-07 改写过：它在 `core.scroll(.lines(-24))` 之后又 `emitOutput("new-line")`。结果芯片的观察者被触发了 1 次，期望是 0 次。
- 先查清是哪一个被观察属性变了：`tabActivityState`、`tabDisplayLabel()`、`hasUnreadOutput`、`hasCompletedUnreadTask`、`bellActive` 逐个排查，报告里写清楚。
- 如果是 P2-07 的滚动发布（`TerminalScrollPublication` 等）把滚动或历史输出计数带进了芯片会读的状态，那就是产品缺陷：滚动状态必须和芯片状态分开存放，在所有者那里修。
- 如果是新输出本来就该改变的未读状态（新输出合理地标记未读），那就是测试写错了：这个用例只考「滚动、选区、RTT 不触发芯片」，不要在里面插入新输出；「滚动后新输出计数」的断言移到 P2-07 自己的测试里去。
- 两种情况选哪一种，都要在报告里给出证据。

### F5 · 偶发用例（不用修，只确认）
同一次门禁里，iOS 的 B6/B7 是确定性失败（就是 F3）。macOS 的 chip 用例单独重跑通过了吗？诊断目录：`.build/test-all/20261224-102325-89888/diagnostics/`。看一下就好。

## 验证（都在前台运行）
- `./scripts/test-all.sh --only app,ios`：要求 macos-app 和 ios-tests 全量都通过（结论会是 PARTIAL，这是正常的）。
- `./scripts/test-all.sh --only standards`：要求通过。
- 只跑过滤后的用例不算数。

## 报告
写到 `docs/refactor/cards/P2-07-gatefix.result.md`，内容包括：
- F1–F4 各自的根因和改法，涉及 `文件:行`；
- 改了和删了哪些符号；
- 两条测试命令的 summary 路径和结论；
- 改动文件清单；
- 未完成项。


## 命令形式（重要：只要有一条命令被拒绝，整个运行就会立即结束）
- macOS 定向测试只能用：`/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/<类>/<方法>`（MAS 构建把 `direct` 换成 `mas`）。数据目录、环境变量和构建参数都由脚本设好。**不要在命令前加环境变量赋值**，不要用管道、`&&`、`;`、`cd`，不要用 `xcodebuild` 直接跑。
- 全量测试：`./scripts/test-all.sh --only app,ios` 和 `./scripts/test-all.sh --only standards`。
- 读文件和搜索：用 Read 工具，或 `rg`、`grep`、`sed -n`、`cat`、`ls`、`find`，每条单独执行。
- 编辑文件：用 Edit / Write 工具。

## 续跑说明
上一次运行在定向测试那一步被拒，提前结束了。目前工作区相对卡片开始时只改了 `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift`，应该是 F4 的排查代码。先读这个文件当前的内容，接着做 F1–F4。排查代码最后要删除或者转成正式断言，不要留在交付里。

## 权限说明
- 本次运行不允许 `rm`、`git`、`kill`。如果有整个文件要删除，先把文件内容清空，并在报告的「待 Claude 删除的文件」里列出，由 Claude 删除。
- 需要的命令不在放行列表里而被拒绝时，不要绕过，在报告里写明。
