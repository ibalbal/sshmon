## P2-06A · iOS 终端分屏统一到 TerminalSplitTree

你是 AirTTY 重构执行代理 agy。只在 `/Users/y/data/ios/sshmon-wt/p2-06a` 工作，主仓库及其他 worktree 只读。与 06B 并行，文件严格独占。

### 0. 唯一目标

将 iOS 现有终端分屏布局、叶子、焦点、比例、增删、选择及广播目标统一到 `SSHMonCore.TerminalSplitTree`，删除独立终端分屏模型。保留 iPad 伴随模式、现有页面及会话生命周期。

本卡不接入 `TerminalSessionCore`，不切换渲染器，不实现存档恢复。

### 1. 先读

- `GEMINI.md`、`docs/refactor/PLAN.md` 执行总则、阶段 2、§5。
- `docs/refactor/TASKS.md`、`docs/refactor/cards/ACTIVE.md`。
- `docs/refactor/cards/P2-00-interface.md` §7、§10、用户裁定 E、§13.9.3。
- `docs/refactor/dispatch/P2-0506-plan-codex.last.md` §1.2、§2.3、§2.4、§3、§4.2-E。
- `docs/refactor/dispatch/P2-05A-agy.md` 的树操作与删除要求。
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift` 及对应 `TerminalSplitTreeTests.swift`。
- `.claude/skills/apple-design/SKILL.md`。

前置为 P2-02a、P2-09 已释放文件、P2-06-0 公共基线已合入（agy 执行、Claude 审查提交）。确认 `wireSession` 已调用 `bindTerminalAppearance(to:)`，字号菜单已调用控制器缩放方法。缺少时写质询，停止依赖该基线的修改。

### 2. 范围

共享树拥有终端叶子、布局、比例和焦点。平台拥有会话对象、UUID 映射、伴随内容、窗口宽度、第一响应者、广播开关及生命周期。

iPad 每树最多 8 个终端叶子，iPhone 最多 2 个。保留现有双终端和伴随操作。新增多窗格入口、窄窗口新交互、Stage Manager 与外接键盘新增交互须先获原型审批，未批准时只完成模型能力和现有交互迁移。

保留监控 + 终端、Diff + 终端、SFTP + 终端。伴随内容不占终端叶子，不伪造 UUID。

### 3. 允许修改

以下路径相对 `App/iOS/`，仅限列明职责。

- `Stores/TerminalStore.swift`，分屏、选择、关闭、广播、现有创建与重新附着后的布局登记。
- `Terminal/TerminalSplitWorkspaceView.swift`，树布局、拖动、焦点、伴随组合。
- `Terminal/MobileFullScreenTerminalView.swift`，活动会话、标签选择、尺寸变化、已有第一响应者交接。
- `Terminal/TerminalTabStrip.swift`，仅分屏菜单、右侧打开、广播与选中状态。
- `Lifecycle/MobileLifecycleCoordinator.swift`，仅 `notifySessionEventIfNeeded` 的实际可见会话判断。
- `SSHMonIOSApp.swift`，仅 `terminal-split` Demo 现有会话初始化。
- `Testing/MobileIOSFeatureVerificationSuite+ProtocolTests.swift`，仅注册分屏验证。
- 新增 `Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift`。
- 本卡证据与报告 `docs/refactor/phase-2-evidence/p2-06a.md` 及 `p2-06a/`。

**禁止**修改其他文件，尤其 `mesh/**`、`Packages/**`、`project.pbxproj`、06B 全部文件、控制器及其扩展、`TerminalSessionPage.swift`、`TerminalRepresentable.swift`、`MobileAppModel.swift`、验证套件主文件。禁止改连接、认证、凭据、渲染、存档、外观、设置及新增页面。

### 4. 实现要求

1. `TerminalStore` 持有唯一可选 `TerminalSplitTree`。无会话时无树，首次展示使用真实 `session.id` 初始化。会话集合继续持有控制器，树只存 UUID。
2. `selectedSessionID` 保留既有读写入口，改为统一选择语义的计算属性。外部深链、Cockpit、Fleet、搜索、预览、快捷键走同一选择逻辑，禁止再存一份焦点。
3. 已在树中的目标直接 `focus`。选择其他标签时按既有目标窗格语义替换，保留其他可见会话及合理比例。不得把全部后台标签自动铺进树。
4. 新开、复用、重复分屏、右侧打开、重新附着和关闭均从所有者更新树。先检查容量及重复 ID，再创建会话，拒绝分屏不得额外启动连接。
5. 使用 `split`、`remove`、`focus`、`setRatio`、`leaves`、`neighbor` 和 `equalize` 对应共享操作。无冻结替换 API 时仅用公开树操作完成组合，禁止复制树算法。
6. 横向表示左右，纵向表示上下。按节点递归布局，终端分隔条按 split ID 更新比例，双击只复位该条至 0.5。树负责 0.1–0.9 限制，平台可按实际可用尺寸保护最小显示空间。
7. 关闭叶子后采用共享树的焦点结果，关闭最后可见叶时从剩余真实标签恢复展示，全部关闭时退出工作区。关闭明确 ID 不得因焦点变化误关其他会话。
8. 伴随内容作为平台组合状态，伴随比例可独立保存。切换伴随、单屏、双屏及紧凑宽度不得丢会话、重复挂载同一终端视图或遗留隐藏广播目标。
9. 广播只向当前实际展示的不同终端叶子发送，每目标一次，不回发来源。保留只读限制，离开有效广播布局立即停用。通知抑制只依据前台实际可见会话。
10. `TerminalSessionPage` 继续接收 `isActive`、`onFocusRequested`。标签、活动标题、快捷键、焦点描边和第一响应者应指向同一真实会话。
11. 保留公共基线的外观绑定与缩放调用。不得在 `TerminalStore` 添加任何外观传播、字号持久化或新外观状态。

### 5. 必须删除

- `TerminalStore.SplitPaneFocus`、`secondarySessionID`、`focusedSplitPane`、终端布局的独立 `splitFraction`。
- `primarySession` / `secondarySession` 的主副槽位推断及任意候补算法。
- 独立可写 `splitMode` 中记录终端单屏、双屏拓扑的状态。原 `SplitWorkspaceMode` 如保留仅作菜单展示或派生值，伴随模式可独立表达。
- `MobileFullScreenTerminalView.stripFocusedSession` 的主副分支和 `selectionBinding` 内的随机 UUID 兜底。
- `TerminalSplitWorkspaceView` 固定主副终端布局、所有直接主副槽位赋值及双元素广播目标数组。

保留 `duplicateSessionIntoSplit`、`toggleSplitModeOnRegularWidth` 等真实用户操作的语义，内部统一走树。不得用同义字段复刻旧模型。

### 6. 执行纪律

agy 不拆卡、不开 `/swarm`、不启动子代理。不读 `.git`，不运行 git，不 commit、不 push。Claude 维护任务表、占用表和合入。

先写 RED 行为测试，再建统一实现、迁移全部调用方、删除旧实现。禁止豁免标志、调用点补丁、新旧并存、吞错、测试特例及放宽断言。零假按钮，不修改系统网络配置，不上传文件。范围冲突写质询，禁止越界补接口。

### 7. RED-first 验收

| 编号 | 通过条件 |
|---|---|
| A1 | 空工作区、首个会话、重复 ID、无效目标、最后关闭均无虚假叶子 |
| A2 | 同主机、跨主机、已有标签右侧打开及新建分屏均使用唯一真实 UUID |
| A3 | iPad 第 8 叶成功、第 9 叶拒绝；iPhone 第 3 叶拒绝；拒绝无额外会话 |
| A4 | 嵌套布局、单条比例调整与复位、关闭主叶和非焦点叶符合共享树语义 |
| A5 | 点击、标签、编号快捷键、深链切换一致；明确 ID 的写入及关闭目标不漂移 |
| A6 | 广播关闭无误投，开启只发送到实际可见其他终端一次，隐藏或伴随不接收 |
| A7 | 监控、Diff、SFTP 伴随模式仍可操作，伴随叶子数为零，紧凑与常规宽度切换保留会话 |
| A8 | 前后台通知抑制、Demo、原有终端选择与关闭行为通过，旧分屏状态零残留 |

先记录 RED 的失败用例与原因，再记录 GREEN。使用真实 Store、共享树和现有 Preview 会话；测试不得启动未经授权的真实远端连接。新增测试通过现有 `runProtocolAndLifecycleChecks` 进入 `runAll()`。

### 8. 验证命令

执行本卡下方《两卡共用验证命令》，使用独立模拟器，保存 RED、GREEN、构建及删除检查证据。不运行 `test-all.sh`。

```sh
rg -n 'SplitPaneFocus|secondarySessionID|focusedSplitPane|\bsplitFraction\b|stripFocusedSession' App/iOS
```

上述旧符号应零命中。另人工核对 `selectedSessionID`、`splitMode`、主副会话推断与广播目标来源。

### 9. 证据与交付

一页报告写入 `docs/refactor/phase-2-evidence/p2-06a.md`。列明实际修改文件、删除符号、树与伴随职责、RED/GREEN 输出摘要、模拟器型号、截图/日志路径、未完成项及质询。

证据放 `docs/refactor/phase-2-evidence/p2-06a/`，至少覆盖 iPad 双终端、三种伴随、焦点切换、关闭主叶、iPhone 紧凑布局。缺少原型审批或真机证据如实标注，不宣称阶段门禁 PASS。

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

