## P2-06B · iOS 终端外观统一到 TerminalAppearanceStore

你是 AirTTY 重构执行代理 agy。只在 `/Users/y/data/ios/sshmon-wt/p2-06b` 工作，主仓库及其他 worktree 只读。与 06A 并行，文件严格独占。

### 0. 唯一目标

将 iOS 终端已有的全局外观偏好、设置、会话初始化和实时更新统一到 `SSHMonCore.TerminalAppearanceStore`。删除 `MobileTerminalFontStore`、重复持久化及手工字号广播。保留单会话临时缩放、动态字体、主题与既有交互。

不接入 `TerminalSessionCore`，不切换渲染器，不增加设置项。

### 1. 先读

- `GEMINI.md`、`docs/refactor/PLAN.md` 执行总则、阶段 2、§5。
- `docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
- `docs/refactor/cards/P2-00-interface.md` §7、§10、§13.4、§13.7、用户裁定 F。
- `docs/refactor/dispatch/P2-0506-plan-codex.last.md` §1.2、§2.3、§2.4、§3、§4.2-F。
- `docs/refactor/dispatch/P2-05B-agy.md`。
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift` 及对应 `TerminalAppearanceStoreTests.swift`。
- `.claude/skills/apple-design/SKILL.md`。

前置为 P2-02a、P2-09 已释放文件、P2-06-0 公共基线已合入（agy 执行、Claude 审查提交）。确认 `bindTerminalAppearance(to:)`、`adjustTerminalFontSize(by:)`、`resetTerminalFontSize()` 已存在。缺少时写质询，停止依赖该基线的修改。

### 2. 范围

共享 Store 拥有字体族、基础字号、行高、明暗终端主题 ID、连字、光标、视觉铃、OSC52、scrollback 及契约规定的输入跟随偏好。本卡只接通现有 iOS 设置和现有宿主能够真实应用的能力。

平台拥有单会话临时缩放、Dynamic Type 环境、实际显示字号、字号 HUD、系统配色及 App 全局外观选择。`MobileAppModel.appearanceMode` 继续管理 App 的系统/浅色/深色模式。

`scrollToBottomOnInput` 属于 2b-2 B1。以当前冻结源码为准，不补字段、不复制、不抢接输入跟随。既有 SwiftTerm 渲染、硬编码历史容量及 Core 布局版本接线留给 06C。

### 3. 允许修改

以下路径相对 `App/iOS/`，仅限列明职责。

- `MobileAppModel.swift`，仅终端外观实例装配、生产与 Demo 隔离，不改连接、启动及深链。
- `Stores/TerminalStore+Appearance.swift`，公共基线提取的外观绑定。
- `MobileTerminalSessionController.swift`，仅外观依赖、初始字号、临时缩放、观察与释放。
- `MobileTerminalSessionController+BridgeAndPreview.swift`，仅删除旧 Store、字号回调、缩放方法和 Preview 外观隔离。
- `MobileSettingsView.swift`、`Settings/MobileSettingsDisplayTerminalCard.swift`，仅终端外观数据来源、字号范围及预览。
- `Terminal/TerminalSessionPage.swift`，仅字号 HUD、边界反馈与动态字体呈现。
- `Terminal/TerminalRepresentable.swift`，仅现有外观、动态字体与终端视图同步。
- `Testing/MobileIOSFeatureVerificationSuite.swift`，仅迁移旧字号断言并注册外观验证。
- 新增 `Testing/MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift`。
- 本卡证据与报告 `docs/refactor/phase-2-evidence/p2-06b.md` 及 `p2-06b/`。

**禁止**修改其他文件，尤其 `mesh/**`、`Packages/**`、`project.pbxproj`、06A 全部文件、`Stores/TerminalStore.swift`、`SSHMonIOSApp.swift`、`TerminalTabStrip.swift`、分屏与全屏容器、生命周期协调器。禁止改连接、认证、凭据、输入队列、活动探测、渲染器及新增页面或设置项。

### 4. 实现要求

1. 生产 App 只创建一个 `@MainActor TerminalAppearanceStore`，设置、控制器和会话绑定取得同一实例。允许在本卡文件内定义唯一装配入口，禁止每会话新建 Store 或复制偏好。
2. 利用公共基线的 `bindTerminalAppearance(to:)` 完成真实绑定。所有既有会话、新开、复制分屏、重新附着、隐藏再显示均应用当前偏好。保留现有调用签名，不要求 A 改文件。
3. 使用 Observation 驱动更新，确保多次修改持续生效、会话释放后无观察泄漏。删除遍历 `sessions` 的字号传播、持久化回调及手工通知。
4. iOS 基础字号统一为 11–22 pt，默认沿用 Store 默认值 13 pt。平台集中处理读取、写入及边界，Store 中合法的 10 pt 在 iOS 不得显示成基础字号 10 pt。
5. 设置页直接读写共享基础字号，取消页面持久偏好副本。保留原有按钮、实时预览、无障碍布局及反馈，越界按钮正确禁用。
6. 捏合、现有菜单放大缩小只改当前会话临时偏移。全局字号改变时保留相对偏移，未缩放会话跟随全局。`resetTerminalFontSize()` 清除偏移，回到当前共享基础字号对应的显示值。
7. `mobileTerminalFontSizeChanged` 不再持久化或广播。程序应用外观与用户缩放走同一所有者，处理 SwiftTerm 的半点取整、有效范围和回调，禁止反馈循环、累计误差和临时豁免开关。
8. 区分基础字号、系统动态字体和临时缩放。实际显示按当前环境计算，Dynamic Type 变化与恢复不得写回基础字号、污染临时偏移或重复缩放。HUD 与预览反映各自实际语义。
9. 保留现有 `applyAppearance(isDark:)` 和系统/浅色/深色行为。按当前配色解析 Store 的明暗终端主题偏好，现有宿主无法表达的独立调色板留给 06C，禁止伪造主题支持。
10. `ios.appearance.mode.v1` 属于 App 全局外观，保留。旧终端字号键直接删除，不迁移。禁止直接写 `airtty.terminal.*` 或新增一套终端偏好键。
11. Demo、Preview、测试使用独立临时偏好域，不写生产 Store。保留现有预览工厂签名和 `TerminalSessionPage` 的焦点接口。
12. SwiftTerm 外接键盘 ⌘0 当前硬编码 13 pt，禁止以数值猜测其来源。若冻结 API 无法识别独立重置事件，在报告明确列为 06C 待接能力。

### 5. 必须删除

- `MobileTerminalFontStore` 及其 `defaultsKey`、`defaultSize`、`minSize`、`maxSize`、`currentSize`、`save(_:)`。
- `ios.terminal.fontSize.v1` 的常量、读取、写入及引用。
- `MobileTerminalSessionController.onFontSizePersisted`、`applySharedFontSize(_:)` 及全部调用。
- `bindTerminalAppearance(to:)` 内旧的跨会话字号广播实现，改为共享 Store 绑定。
- `MobileSettingsView` 的独立 `@State terminalFontSize`、重新读取旧键逻辑、设置卡中遍历会话应用字号的代码。
- 验证套件第 7 项对旧 Store 9–24 pt 基础字号的断言，保留原有搜索断言并改测真实平台边界。

允许保留表示当前实际显示值的会话 `fontSize`，不得作为全局偏好的第二来源。

### 6. 执行纪律

agy 不拆卡、不开 `/swarm`、不启动子代理。不读 `.git`，不运行 git，不 commit、不 push。Claude 维护任务表、占用表和合入。

先写 RED 行为测试，再建统一实现、迁移全部调用方、删除旧实现。禁止豁免标志、调用点补丁、新旧并存、吞错、测试特例及放宽断言。零假按钮，不修改系统网络配置，不上传文件。冻结能力不足写质询，禁止越界补接口。

### 7. RED-first 验收

| 编号 | 通过条件 |
|---|---|
| B1 | 设置与多个会话引用同一生产 Store，旧字号键和直接终端偏好持久化零残留 |
| B2 | 基础字号默认 13，11–22 边界正确，Store 原有 10 pt、越界与异常输入正确处理 |
| B3 | 两个会话及分屏会话连续修改全局字号实时一致，新开及重新显示读取最新值 |
| B4 | 捏合和菜单缩放只影响当前会话，Store 字号、版本及其他会话不变，菜单重置回当前基础值 |
| B5 | 全局 13→15，已缩放 +2 的会话保持相对关系，未缩放会话跟随；往返无累计漂移 |
| B6 | Dynamic Type 默认、最大辅助字号及恢复不污染偏好，设置布局与 HUD 正确 |
| B7 | 系统/浅色/深色切换保留既有表现，纯主题变化不触发额外字号修改 |
| B8 | Demo、Preview、测试不写生产偏好，会话释放无持续观察和重复回调 |
| B9 | 同偏好迁移前后截图对照，保留第 7 项原有多匹配搜索能力；删除清单零命中 |

先记录 RED 的失败用例与原因，再记录 GREEN。测试使用真实共享 Store、隔离的 UserDefaults 域、现有控制器及终端视图。不得仅测试常量或源码文本。

### 8. 验证命令

执行本卡下方《两卡共用验证命令》，使用独立模拟器，保存 RED、GREEN、构建及删除检查证据。不运行 `test-all.sh`。

```sh
rg -n 'MobileTerminalFontStore|ios\.terminal\.fontSize\.v1|onFontSizePersisted|applySharedFontSize' App/iOS
rg -n 'airtty\.terminal\.|ios\.appearance\.mode\.v1' App/iOS
```

第一条应零命中。第二条人工核对无直接读写共享终端偏好键，允许保留 App 全局外观键。

### 9. 证据与交付

一页报告写入 `docs/refactor/phase-2-evidence/p2-06b.md`。列明实际修改文件、删除符号、Store 装配、临时缩放与动态字体语义、RED/GREEN 输出摘要、截图/日志路径、冻结能力限制及质询。

证据放 `docs/refactor/phase-2-evidence/p2-06b/`，至少覆盖设置、双会话、分屏、明暗、最大辅助字号、临时缩放与重置。无法验证的真机行为及 06C 待接项单列，不宣称阶段门禁 PASS。

---


## 四、两卡共用验证命令

**Claude 保存时将本节分别附入两张卡的 §8。** 每张卡附入后仍低于 120 行。下面使用当前仓库已有的真实入口。

`scripts/test-all.sh:236–237` 的 iOS 步骤仅调用 `bash scripts/build-ios.sh`。当前工程没有独立的 iOS XCTest 目标，模拟器行为验证使用 `SSHMonIOSApp.swift:236–245` 的 Debug App 内置套件。

```sh
# 在本卡 worktree 根目录执行。A、B 分别使用不同的已启动模拟器。
xcrun simctl list devices available
export UDID='<本卡独占的模拟器 UDID>'

# RED 和 GREEN 各执行一次构建及 App 内验证。
CONFIGURATION=Debug CODE_SIGNING_ALLOWED=NO \
  IOS_DESTINATION="platform=iOS Simulator,id=$UDID" \
  bash scripts/build-ios.sh

APP="$PWD/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app"
test -d "$APP"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
xcrun simctl install "$UDID" "$APP"

# 使用本次运行独有的报告文件，避免误读上一次结果。
DATA=$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data)
REPORT="$DATA/tmp/p2-06-$(date +%Y%m%d-%H%M%S).txt"
xcrun simctl launch --terminate-running-process --console \
  "$UDID" "$BUNDLE_ID" --run-ios-unit-tests "--test-report=$REPORT"
test -s "$REPORT"
cat "$REPORT"

# GREEN 要求报告存在、实际执行用例且失败数为零。
grep -Eq '^PASSED=[1-9][0-9]* FAILED=0$' "$REPORT"
bash scripts/check-unwired-hooks.sh
```

现有 Demo 截图入口可直接复用。

```sh
xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" \
  --demo --screen=terminal-split --appearance=dark

xcrun simctl launch --terminate-running-process "$UDID" "$BUNDLE_ID" \
  --demo --screen=terminal --appearance=light --dynamic-type=ax5
```

画面稳定后使用 `xcrun simctl io "$UDID" screenshot <本卡证据文件路径>` 保存。两卡分别使用自身证据目录，不共享模拟器、不覆盖对方报告。

RED 阶段保留预期失败输出。GREEN 阶段要求构建成功、验证套件实际运行且 `FAILED=0`、零假按钮检查通过。若模拟器、依赖或运行环境阻塞，记录具体失败及剩余验证，禁止将构建成功等同于行为验收通过。

