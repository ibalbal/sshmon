# P2-07 门禁修复结果

卡片方案 / 我的方案 / 理由

卡片方案：删掉 `JumpToLatestCopy.text(_:_:)` 的 locale 二选一，P2-07 文案改走各平台现有本地化，并在 String Catalog 里补条目（含 1 行 / N 行）。若类型因此无用，整个删掉。

我的方案：删掉 `JumpToLatestCopy`。文案只经 `L10n`（macOS 菜单用已有的 `menuTr`）。`JumpToLatestText` 只做两件事：把「1」和其余次数选到两个目录键，以及在 macOS 上读 `AppLanguageStore` 让 SwiftUI 跟着语言刷新。同一张表进两端的 `Localizable.xcstrings`。

理由：`L10n` 只格式化 `%@` / `%lld`，不展开 String Catalog 的 plural variations；次数标签还有 `999+`，不能用一个整数占位。项目里已有的计数文案就是两条格式键，不是 stringsdict。语言状态仍只有 `AppLanguageStore`（macOS）和 `L10n` 一份，没有第二套中英对照表。代价：原型里原来走 `text(zh, en)` 的摆设文案（「终端配色方案」等）现在也走 `L10n.tr`，目录里没有的键会回落到中文键本身。产品文案六条都进了目录。

## F1 · 视图菜单标题

根因：`buildViewMenu()` 把菜单标题改成了自造文案「显示 / View」。`MacOSOptimizationRegressionTests+SettingsAndMenu.swift:96` 按 `menuTr` 的「视图」取菜单，取不到。

改法：标题改回 `menuTr("视图")`（`ApplicationDelegate+MainMenuBuilder.swift:108`）。「回到最新」菜单项保留，文案改为 `menuTr("回到最新")`（同文件 `:131`），快捷键仍是 End。

全量 macOS 里 `testMainMenuShortcutsAndSmartWorkspaceRouting` 通过。

## F2 · 本地化

根因：`JumpToLatestCopy.text` 自己看 locale，和 `menuTr` / `L10n` / String Catalog 各存一份译文。

改法：

- 删除 `JumpToLatestCopy` 和 `text(_:_:)`。
- `JumpToLatestText`（`App/Shared/InProcess/JumpToLatestButton.swift:31-58`）转发 `L10n.tr` / `L10n.format`。`@MainActor` 是因为 `AppLanguageStore.shared` 在主线程上；非主线程读取会编译失败。
- macOS 菜单：`menuTr("回到最新")`。设置开关：`TerminalAppearanceMenuButton.swift:238`。iOS 卡片：`MobileSettingsDisplayTerminalCard.swift:91-98`。
- 原型调用方改到 `JumpToLatestText.localized` / 产品属性：`JumpToLatestPrototype.swift`、`JumpToLatestSettingsMock.swift`、`JumpToLatestPrototypeModel.swift:76-81`。
- 两端目录各加六条（`extractionState: manual`，en + zh-Hans）：`回到最新`、`1 行新输出`、`%@ 行新输出`、`回到最新（⌘End）`、`打字时回到底部`、说明全文。`newLines` 在标签为 `"1"` 时用第一条，其余用 `%@`（`JumpToLatestButton.swift:40-42`）。这是目录键选择，不是按场景开的豁免。
- `JumpToLatestPrototypeTests.swift:39-51` 用 `AppLanguageStore` 切换 zh-Hans / en，检查标题、1 行、128 行、999+ 和开关标题。

`rg JumpToLatestCopy`（全工作区 `*.swift`）零命中。残留的 `func text(` 属于别的类型：`TerminalSessionStateModel`、`AirTTYConnectionPromptFixtures`、`AirTTYRoute`、`UITextInput`，没有改。

## F3 · iOS 设置卡片 AX5 高度（停，请 Claude 裁定）

根因：新增开关和说明用了不封顶的 `.font(.footnote)`。同一张卡在 AX5 下由 `MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:293-295` 要求 `140 ≤ height < 900`。

已按卡片改完，没有放宽上限：

- 说明放进卡片、开关下方（`MobileSettingsDisplayTerminalCard.swift:89-101`）。
- 开关标题 `MobileType.subheadlineStrong`，说明 `MobileType.caption`，颜色 `MobilePalette.secondary`。`accessibilityHint` 用同一句说明。
- 没有加 `lineLimit`，没有改 `900`。

实测（`sizeThatFits`，宽 390）：

| 运行 | iPhone | iPad |
| --- | --- | --- |
| 原门禁 `20261224-102325-89888`（`.font(.footnote)`） | 1058.0 | 1011.5 |
| 本次 `20261224-112251-19200`（`MobileType.caption`，说明在卡片内） | 1057.6666666666665 | 1011.0 |

单独重跑 3/3 失败：`diagnostics/ios-tests/1/`（iPhone）、`diagnostics/ios-tests/2/`（iPad）。

原因：`MobileType.caption` 是 `Font.system(.caption)`，`subheadlineStrong` 是 `Font.system(.subheadline)`，AX5 下继续放大。这张卡已有的 AX 处理是「辅助字号时改为纵向排、步进按钮用最小点击尺寸」（同文件 `:42`、`:65`、`:144-153`），并不封顶文字样式。终端预览字号另有 24pt 上限，设置文案没有。说明约五十字，放进卡片后内容更窄、换行更多；字号从 footnote 换成 caption 后，实测高度只少了不到 1pt。新增的开关行和这段说明在 AX5 下装不进改前就写死的 900。到此停止，没有再挤布局。

## F4 · 标签芯片观察者

根因是测试插了一行新输出，不是滚动状态进了芯片。

证据：临时诊断（已从测试里删除）在 `scroll(.lines(-24))` + 选区 + RTT + `emitOutput("new-line\r\n")` 之后记录每个属性。日志 `/tmp/airtty-app.z8ar8U/xcodebuild.log:2091`：

`tabActivityState` idlePrompt → runningCommand（1 次）；`tabDisplayLabel()` 也记了 1 次，但主标题前后都是「终端」（它读了活动状态）；`hasUnreadOutput`、`hasCompletedUnreadTask`、`bellActive`、`status` 都是 0 次；`historyOutputCount` 在自己的键上变成 `Optional(1)`，芯片不读这个键。

原门禁里这条用例单独重跑 3/3 失败（见 F5），失败值是观察者 1 次、期望 0 次。去掉 `emitOutput` 之后，同一窗口只做滚动、选区和 RTT，全量 macOS 里该用例通过（`ObservationAndActivitySnapshotTests.swift:129-143`，`scrollbackDistance == 24`，`historyOutputCount == 0`，芯片观察者 0）。后面的 OSC 133 / `htop` 仍要求活动观察者 ≥ 1（`:145-160`）。

「滚动后新输出计数」本来就在 `TerminalCoreEmulationTests.swift:175-186`：滚走后 `historyOutputCount == 0`，再来 8 行后 `== 8`。没有把滚动计数写进芯片状态，也没有改 `ActivityDetector` 或 `publishState`。

曾把「先等 1 行再发 8 行、期望总数 9」塞进这个用例，`20261224-110950-2024` 失败：`Optional(1) != Optional(9)`。`TerminalScrollPublication.project`（`TerminalScrollPublication.swift:21-34`）在一次发布后的 250ms 内保持已发布的次数，尾沿再采样。那条插入和节流对着干，已撤回。该文件相对任务开始时无改动。

## F5 · 偶发确认

原门禁 `.build/test-all/20261224-102325-89888/summary.txt:102-112`：

- 芯片用例单独重跑 3/3 失败，不是偶发。本次按 F4 改测试后，全量 macOS 通过。
- iOS B6/B7 单独重跑 3/3 失败，就是 F3，本次改完后仍是 3/3。

另：`20261224-111639-8141` 的 macOS 全量有一次 `testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring` 失败（同文件 `:408-409`，预览可见性和抽屉）。该函数体没有改。同一次门禁的单独重跑 0/3 失败（passed, passed, passed）。下一次全量 `20261224-112251-19200` 为 600 通过、0 失败。不作为本卡缺陷。

## 删除的符号

- `JumpToLatestCopy`
- `JumpToLatestCopy.text(_:_:)`（按 locale 选中文或英文）

`rg JumpToLatestCopy` → 零命中。没有清空整个文件。待 Claude 删除的文件：无。

新增符号：`JumpToLatestText`（及 `localized` / `formatted` / `newLines` / `title` / `shortcutHelp` / `scrollOnInputTitle` / `scrollOnInputFootnote`）。原型扩展：`settingsSectionTitle`、`appearanceTitle`、`fontSizeTitle`、`settingsTitle`、`terminalsBack`。

## 测试

RED：`.build/test-all/20261224-102325-89888/summary.txt`，结论 FAIL。四条失败：视图菜单、芯片观察者、iPhone AX5 1058.0、iPad AX5 1011.5。

GREEN（macOS）：`.build/test-all/20261224-112251-19200/summary.txt`

- 命令：`./scripts/test-all.sh --only app,ios`
- 结论：FAIL，标记 PARTIAL，退出码 1（ios-tests 未过；`--only` 本身就会标 PARTIAL）
- macos-app：PASS，600 通过，0 失败
- ios-tests：FAIL，167 通过，2 失败，即上面的两条 AX5 高度
- ios-build、netd-fixture、required-tests（本轨道已执行的 macOS 项）：PASS

标准：`.build/test-all/20261224-112230-14252/summary.txt`

- 命令：`./scripts/test-all.sh --only standards`
- 结论：PARTIAL，退出码 0
- apple-standards、data-isolation、unwired-hooks、go-file-size：PASS
- 目录：macOS 0/2603 缺 en，iOS 0/845 缺 en

过滤后的单测不算验收。F4 的属性日志是诊断，不是验收。

## 改动文件

- `App/macOS/App/ApplicationDelegate+MainMenuBuilder.swift`
- `App/macOS/Terminal/Views/TerminalAppearanceMenuButton.swift`
- `App/macOS/Resources/Localizable.xcstrings`
- `App/Shared/InProcess/JumpToLatestButton.swift`
- `App/Shared/InProcess/Prototypes/JumpToLatestPrototype.swift`
- `App/Shared/InProcess/Prototypes/JumpToLatestPrototypeModel.swift`
- `App/Shared/InProcess/Prototypes/JumpToLatestSettingsMock.swift`
- `App/iOS/Settings/MobileSettingsDisplayTerminalCard.swift`
- `App/iOS/Resources/Localizable.xcstrings`
- `App/Tests/SSHMonAppTests/JumpToLatestPrototypeTests.swift`
- `App/Tests/SSHMonAppTests/ObservationAndActivitySnapshotTests.swift`

## 自查（AGY §2）

- 关联对象、新单例、扩展里偷挂状态、反射、swizzle：无。读的是已有的 `AppLanguageStore.shared`，语言的所有者。
- 场景布尔、`isTesting`、预览进程分支：无。`#if os(macOS)` 只包住 macOS 才有的语言存储。
- `didSet` 对账、双路径、过渡开关：无。
- `try?`、空 catch、把错误变成空结果：无。
- 为测试加的 `sleep`、放宽断言：无。F3 的 900 没改。F4 没有把期望改成 1。
- `newLines` 的 `label == "1"`：见开头，两条目录键，不是场景豁免。
- 新增或修改的锁：无。

## 质询 / 未完成

- F3 未完成。按字体规范和卡片内说明改完后，AX5 高度仍是 iPhone 1057.67、iPad 1011.0，上限 < 900。请裁定：提高这张卡的高度上限、缩短说明，还是给设置文案另定 AX 封顶。本卡没有继续改布局。
- 原型摆设文案没有逐条进 String Catalog，缺键时显示中文键。产品六条已入库。
- 未提交。未改 `docs/refactor/TASKS.md`。

## 第 2 轮

按卡片方案做，没有另起方案。`capped` 是提示自己的数据：只在 `JumpToLatestHint.init(count:)` 里和 999 比一次，视图不再比较数字，只按这个标志选目录键。

### R1 · 删掉 `observeLanguage()`

`JumpToLatestText` 删整枚。SwiftUI 文案改为 `Text("键")`，`.help` / `.accessibilityLabel` / `.accessibilityValue` 走接受 `Text` 的重载。语言仍由根部 `withAppLanguageEnvironment()` 注入 `\.locale`。

- 按钮：`JumpToLatestButton.swift:139-147`（`Text("回到最新")`、`Text("回到最新（⌘End）")`）。
- 行数：同文件 `:27-34`、`:89-94`、`:151-157`。
- macOS 设置开关：`TerminalAppearanceMenuButton.swift:237-239`。
- iOS 设置开关与说明：`MobileSettingsDisplayTerminalCard.swift:90-100`。

没有留下需要 `String` 的产品调用，所以没有再用 `AppLanguageStore.shared.tr` / `L10n.tr`。菜单「回到最新」仍是第 1 轮的 `menuTr`。

### R2 · 复数，不再比较 `"1"`

改类型前查过构造方和读取方。生产构造都是 `init(count:)`，调用点不用改：`TerminalSessionPage.swift`、`TerminalFloatingOverlayPills.swift`、`WorkbenchLocalTerminalPane.swift`。原型构造 `JumpToLatestPrototypeModel.swift:33-36` 仍转给 `init(count:)`。读取方是胶囊、无障碍值和测试，已一起改。

- `JumpToLatestHint.newLines(count:capped:)`：`JumpToLatestButton.swift:11`。封顶在 `:15-21`：`count > 999` 时 `capped == true`，计数保留原值。
- 未封顶：`Text("\(count) 行新输出")`。封顶：`Text("999+ 行新输出")`。同文件 `:27-33`。
- 两端目录删掉 `1 行新输出`、`%@ 行新输出`。新键 `%lld 行新输出`：英文 plural one = `1 New Line`，other = `%lld New Lines`；中文是 `%lld 行新输出`。另加 `999+ 行新输出` / `999+ New Lines`。`App/macOS/Resources/Localizable.xcstrings:4-48`，`App/iOS/Resources/Localizable.xcstrings` 同样一块。
- 测试：`JumpToLatestPrototypeTests.swift:20-22`、`:32` 改为 `count` + `capped`。`:38-57` 对编译后的 lproj 断言：中文 1 / 128，英文 one = `1 New Line`、other = `128 New Lines`，以及 `999+ New Lines`。

### R3 · 原型不再借用产品文案类型

删掉 `extension JumpToLatestText`（原 `JumpToLatestPrototypeModel.swift:76-82`）。原型文字直接写 `Text("键")`，没有进 String Catalog。

- `JumpToLatestPrototype.swift:58`、`:106`、`:119`。
- `JumpToLatestSettingsMock.swift:13-30`、`:45-63`、`:95-117`、`:131`。产品开关和说明用同一句目录键，摆设行（配色、字体、开/关等）只是字面量。

### F3 · 高度上限与说明

- 上限改为 `< 1400`，下限仍是 140。`MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:294-296`。旁注写明：只防止布局失控；AX5 终端字号封顶仍由 258 行断言；2026-12-24 裁定。258 行仍是 `AX5 cap failed`。
- 说明去掉和标题重复的第一句，只留「关闭后，阅读历史时输入不会移动画面，用「回到最新」返回。」。iOS 卡片 `:97`。两端目录键和英文已换成 `When off, input won’t move the view while you read history; use Jump to Latest to return.`（macOS 目录 `:101-116`，iOS 目录同一段）。
- 删掉开关上的 `.accessibilityHint`。说明本身在卡片里，`:97-100`。

### 删除的符号

- `JumpToLatestText`
- `observeLanguage()`
- `localized(_:)`
- `formatted(_:_:)`
- `newLines(_ label: String)` 以及 `title` / `shortcutHelp` / `scrollOnInputTitle` / `scrollOnInputFootnote`
- `newLines(label: String)`
- 原型扩展：`settingsSectionTitle`、`appearanceTitle`、`fontSizeTitle`、`settingsTitle`、`terminalsBack`

工作区搜索 `observeLanguage`、`JumpToLatestCopy`、`label == "1"`、`JumpToLatestText`：App 下零命中。壳里的 `rg` 不在 PATH（exit 127），这条搜索是用工作区检索做的，不是那条 `rg` 命令本身。

### 测试

- `./scripts/test-all.sh --only app,ios`
  - `.build/test-all/20261224-114224-32234/summary.txt`
  - 结论 PARTIAL，退出码 0（`--only` 标 PARTIAL）
  - macos-app PASS，600 通过，0 失败
  - ios-tests PASS，169 通过，0 失败（iPhone 84、iPad 84）
  - ios-build、netd-fixture、required-tests（本轨道已执行项）PASS
- `./scripts/test-all.sh --only standards`
  - `.build/test-all/20261224-114651-35053/summary.txt`
  - 结论 PARTIAL，退出码 0
  - apple-standards、data-isolation、unwired-hooks、go-file-size：PASS
  - 目录：macOS 0/2603 缺 en，iOS 0/845 缺 en

定向 `JumpToLatestPrototypeTests/testCopy` 在全量之前单独通过：英文复数 one / other 与 `999+` 都对上。第一次用 `String(localized:locale:)` 时语言没切过去（英文期望仍得到中文）；补上 lproj 之后、复数类别仍按进程语言走了 other（`1 New Lines`）。最终测试同时传入语言包和 `Locale`。产品视图不走这条查找，仍是 `Text` + `\.locale`。

### 第 2 轮改动文件

- `App/Shared/InProcess/JumpToLatestButton.swift`
- `App/Shared/InProcess/Prototypes/JumpToLatestPrototype.swift`
- `App/Shared/InProcess/Prototypes/JumpToLatestPrototypeModel.swift`
- `App/Shared/InProcess/Prototypes/JumpToLatestSettingsMock.swift`
- `App/Tests/SSHMonAppTests/JumpToLatestPrototypeTests.swift`
- `App/iOS/Resources/Localizable.xcstrings`
- `App/iOS/Settings/MobileSettingsDisplayTerminalCard.swift`
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift`
- `App/macOS/Resources/Localizable.xcstrings`
- `App/macOS/Terminal/Views/TerminalAppearanceMenuButton.swift`

### 自查（AGY §2）

- 关联对象、新单例、扩展偷挂状态、反射、swizzle：无。
- 场景布尔 / `isTesting` / 预览分支：无。`capped` 是提示的数据，只在 `init(count:)` 写入，见本节开头。
- `didSet` 对账、双路径、过渡开关：无。旧的 `JumpToLatestText` 已删。
- `try?`、空 catch：无。
- 为测试加的 `sleep`、放宽断言：无。`< 1400` 是本轮裁定，旁边写了理由；AX5 字号断言没动。
- 新增或修改的锁：无。

### 质询 / 未完成

- `docs/refactor/design/jump-to-latest/FLOW.md:83` 仍是旧的两句说明。本轮只改了产品和目录，没有改设计文档。
- 未提交。未改 `docs/refactor/TASKS.md`。

## 第 3 轮

按卡片做，没有另起方案。iOS「更多」菜单滚屏项改回已有目录键，并给「锁定历史滚屏」补两端译文。

### 改动

- `App/iOS/Terminal/TerminalTabStrip.swift:307`：用户正在滚屏时的菜单标题从「回到最新输出」改为「回到最新」。该键两端目录已有，英文是 `Jump to Latest`（`App/iOS/Resources/Localizable.xcstrings:50`，`App/macOS/Resources/Localizable.xcstrings:50`）。未滚屏时仍是「锁定历史滚屏」。
- macOS 目录原先没有「锁定历史滚屏」，英文用指定的 `Lock Scrollback`。
- `App/iOS/Resources/Localizable.xcstrings:13187-13203`：新键「锁定历史滚屏」，`extractionState: manual`，en `Lock Scrollback`（`:13193`），zh-Hans「锁定历史滚屏」。
- `App/macOS/Resources/Localizable.xcstrings:40042-40058`：同一条，en `Lock Scrollback`（`:40048`）。

`App` 下检索「回到最新输出」零命中。会话里 `grep -rn` 无法获批，这条是工作区检索，范围是 `App`。`docs/refactor/design/jump-to-latest/FLOW.md:83` 仍有这四个字，是设计说明，不在 `App`，本轮没有改。

没有删除符号。没有新增测试；缺的是目录条目，不是一条会失败的行为断言。

### 测试

- `./scripts/test-all.sh --only app,ios`
  - `.build/test-all/20261224-115325-45430/summary.txt`
  - 结论 PARTIAL，退出码 0（`--only` 标 PARTIAL）
  - macos-app PASS，600 通过，0 失败
  - ios-tests PASS，169 通过，0 失败（iPhone 84、iPad 84）
  - ios-build、netd-fixture、required-tests（本轨道已执行项）PASS
- `./scripts/test-all.sh --only standards`
  - `.build/test-all/20261224-115725-48064/summary.txt`
  - 结论 PARTIAL，退出码 0
  - apple-standards、data-isolation、unwired-hooks、go-file-size：PASS
  - 目录：macOS 0/2604 缺 en，iOS 0/846 缺 en（各比第 2 轮多 1 条，就是「锁定历史滚屏」）

### 第 3 轮改动文件

- `App/iOS/Terminal/TerminalTabStrip.swift`
- `App/iOS/Resources/Localizable.xcstrings`
- `App/macOS/Resources/Localizable.xcstrings`

### 自查（AGY §2）

- 关联对象、新单例、扩展偷挂状态、反射、swizzle：无。
- 场景布尔 / `isTesting` / 预览分支：无。菜单仍按已有的 `isUserScrolling` 选两个目录键。
- `didSet` 对账、双路径、过渡开关：无。旧文案「回到最新输出」已从产品代码去掉。
- `try?`、空 catch：无。
- 为测试加的 `sleep`、放宽断言：无。
- 新增或修改的锁：无。

### 质询 / 未完成

- `docs/refactor/design/jump-to-latest/FLOW.md:83` 仍写「回到最新输出」。不在本轮文件范围内。
- 未提交。未改 `docs/refactor/TASKS.md`。
