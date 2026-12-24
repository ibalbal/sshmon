# P2-07 门禁修复 · 第 2 轮（Grok 执行）

**不要使用任何 MCP 工具、记忆工具、技能或子代理**，只用文件读写和 shell 命令。被拒绝的工具不要重试，直接继续手头的工作。

先读主仓库 `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`，违反即退回。§0 仍然适用：如果你有更简单、更统一的做法，报告开头写明「卡片方案 / 我的方案 / 理由」。

工作区：`/Users/y/data/ios/sshmon-wt/p2-07-wire`。不运行 git，也不读 `.git`。所有命令都在前台运行，报告写完之前不要结束。

## 命令形式（只要有一条命令被拒绝，整个运行就会立刻结束）
- macOS 定向测试只用：`/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/<类>/<方法>`（测 MAS 时把 direct 换成 mas）。命令前不要加环境变量赋值，不要用管道、`&&`、`;`、`cd`。
- 全量测试：`./scripts/test-all.sh --only app,ios`，以及 `./scripts/test-all.sh --only standards`。
- 读文件和搜索：用 Read 工具，或单独执行 `rg` / `grep` / `sed -n` / `cat` / `ls` / `find`。编辑用 Edit / Write。

## 第 1 轮的现状
你上一轮的改动都还在工作区里，未提交，结果文件在 `docs/refactor/cards/P2-07-gatefix.result.md`。Claude 已读完 diff。F1、F4 通过。F2 方向对：删除 `JumpToLatestCopy` 改用项目本地化，这是正确的；但下面三处要按结构改。F3 已由 Claude 裁定。

### R1 · 删除 `observeLanguage()`（补丁写法）
`JumpToLatestText` 在每次取文案时读一次 `AppLanguageStore.shared.resolvedLanguageCode`（还带着 `#if os(macOS)`），好让视图依赖语言变化。「文案跟随语言切换」是横跨全局的事，应由本地化机制统一负责，不能在单个功能里另开一条观察路径。

项目里的惯例：
- SwiftUI 视图直接用 `Text("中文键")`（LocalizedStringKey）。语言由根部的 `withAppLanguageEnvironment()` 注入 `\.locale`，见 `App/macOS/SharedUI/Styles/AppLanguageStore.swift:105`，这类写法在 `App/macOS/Workbench` 中很普遍。
- AppKit 菜单用 `menuTr`。

要求：
- P2-07 的 SwiftUI 文案全部改成 `Text("键")`。`.help` 和 `.accessibilityLabel` 用接受 `Text` 的重载。
- 删除 `observeLanguage()`、`localized(_:)`、`formatted(_:_:)`。确实需要 `String` 的地方，用项目已有的 `AppLanguageStore.shared.tr`（macOS）或 `L10n.tr`。
- 如果 `JumpToLatestText` 最后变成空壳，就整个删掉。

### R2 · 「N 行新输出」用 String Catalog 的复数形式，不再比较字符串 `"1"`
现在是 `label == "1"` 走单独的键，这是按字符串开的特例。改法：
- 提示里改为携带数字。`JumpToLatestHint.newLines` 带 `Int` 计数，再加一个是否封顶的标志（超过 999 显示 999+），封顶的判断在提示的所有者那里做。
- 视图用 `Text("\(count) 行新输出")`，目录里配复数变体：英文 one → "1 New Line"，other → "%lld New Lines"。封顶时用单独一条键 `"999+ 行新输出"`。
- 修改提示类型之前，先 `rg` 查清 `JumpToLatestHint` 的全部构造方和读取方，一并迁移。

### R3 · 原型代码不要借用产品文案类型
`Prototypes/` 下的模拟设置页，通过 `JumpToLatestText.localized("任意键")` 和 `extension JumpToLatestText` 拿到了一套通用的本地化入口，这把产品类型变成了通用工具。原型里的文字一律直接写 `Text("键")`，删掉那个 extension。原型专用的文字不用加进 String Catalog。

### F3 · Claude 的裁定
测试名里的「AX5 封顶」指终端字号封顶，在 `MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:258` 单独断言。卡片总高度 `< 900` 只是一个防止布局失控的粗略范围，按旧卡片的内容定的，并不是产品要求。加了一项设置后卡片变高是正常的。
- 把上限改为 `< 1400`。在断言旁注明它只防止布局失控，AX5 字号封顶由 258 行负责，并注明 2026-12-24 裁定。下限 140 不变。
- 同时改文案：开关标题已经说了「打字时回到底部」，说明文字去掉重复的第一句，只留「关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。」。两端的 String Catalog 同步修改键和英文：「When off, input won’t move the view while you read history; use Jump to Latest to return.」。
- 删掉开关上的 `.accessibilityHint`：说明文字本身就可见，VoiceOver 会把它读出来，加 hint 会重复读一遍。

## 验证
- `./scripts/test-all.sh --only app,ios` 全量通过。
- `./scripts/test-all.sh --only standards` 通过。
- `rg -n "observeLanguage|JumpToLatestCopy|label == \"1\""` 在 App 目录下零命中。

## 报告
在 `docs/refactor/cards/P2-07-gatefix.result.md` 末尾追加「第 2 轮」一节，写明：
- R1–R3 和 F3 各自怎么改，注明文件:行；
- 删除了哪些符号；
- 两条测试命令的 summary 路径和结论；
- 改动的文件清单。
