你是 Codex，执行 AirTTY 重构任务 **P2-02 第一步（P2-02a）：终端会话核心中不依赖 SwiftTerm 新接口的部分**。
第二步（P2-02b：`TerminalSessionCore` 本体、解析线程接线、SSHMonCore 依赖 SwiftTerm）要等 P2-03 合入后再派发。

**执行方说明**
- HEAD 为本卡的派发提交。工作区里另有 P2-01、P2-03 两张卡在**同时**执行，文件集互不重叠。不要 commit。
- 允许修改：
  - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`：新增文件；已有文件只做不改变公开 API 的内部调整；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeTerminalPTYTransport.swift`（新建）；
  - `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`（新建）；
  - `docs/refactor/cards/P2-02.progress.md`、`P2-02.result.md`。
- **不得修改**：
  - `App/**`：本步只新建实现，不迁移调用方，App 里原有的同类代码保留到 P2-05/P2-06 删除；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`（P2-01 在改）；
  - `Packages/SwiftTerm/**`（P2-03 在改）；
  - `Packages/SSHMonKit/Package.swift`：本步**不**加 SwiftTerm 依赖，不 `import SwiftTerm`；
  - 契约 `docs/refactor/cards/P2-00-interface.md`。

  契约有疑问时写进 progress 文件的「质询」一节，按你认为最合理的方式继续，不要停下等待。
- 构建目录用 `.build/p2-02a*`。如果编译错误出自 `SSHMonCore/Connection`（P2-01 正在改），不要动手修，记进 progress 文件，稍后重跑。
- 下面 1～6 项的文件互不重叠，可以拆给子代理并行。共享类型（第 1 项的 `TerminalSignal`、`TerminalLinkSignal`、`TerminalScreenReader`）先由主代理写好，子代理只读。

## 先读
1. `docs/refactor/cards/P2-00-interface.md`：§1 规则 2 与规则 3、§2、§3（了解 `TerminalSessionState` 的字段，本步只建其中各插件输出的类型）、§4、§6.1–§6.2、§7、§11。
2. `docs/refactor/cards/P1-00-interface.md`：Q40（重连期间输入排队）、Q46（`AirTTYTerminalAttachment`）。
3. 要下沉的现有代码（只读，不改）：
   - `App/macOS/Terminal/Session/`：`TerminalActivityStateMachine(+Signals).swift`、`TerminalScreenActivityProbe.swift`、`TerminalTitleResolver(+Conversation).swift`、`TerminalDirectoryTracker.swift`、`TerminalApprovalRegistry.swift`、`TerminalSplitNode.swift`、`SSHTerminalSession+Appearance.swift`、`SSHTerminalSession+Connection.swift`（`queuedInputBytes` 一带的 Q40 排队）；
   - `App/macOS/Workbench/LocalPTYSession.swift:148-275`（外观）与第 301 行附近（`WorkbenchQuotaCoordinator.containsQuotaHint`）；
   - `App/iOS/MobileTerminalSessionController+BridgeAndPreview.swift:243-350`（重复的迟滞逻辑）、`App/iOS/Terminal/TerminalSplitWorkspaceView.swift`；
   - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/` 下已有的 `TerminalActivityHysteresis`、`TerminalScreenActivityProbe(+Patterns)`、`TerminalOutputCoalescer`、`TerminalInputDispatcher`；
   - 对应的 App 测试：`TerminalAIActivityStateTests*`、`AirTTYTerminalDirectoryTests`、`TerminalSplit*Tests`、`ObservationAndActivitySnapshotTests`。

## 1 · 传输协议与共享信号类型（契约 §2、§4）
- `TerminalPTYTransport` 协议，以及 `extension AirTTYTerminalAttachment: TerminalPTYTransport {}`，放在 `SSHMonCore/Terminal/`，只依赖 attachment 现有的方法。
- `FakeTerminalPTYTransport`（`SSHMonCore/Testing/`）：
  - 可以按脚本注入 `AirTTYTerminalEvent`；
  - 记录 write、resize、detach、close 的调用；
  - 可以模拟消费方不取数据时的背压。
- 共享类型：
  - `TerminalSignal`、`TerminalLinkSignal`、`TerminalInputKind`、`TerminalSemanticMark`；
  - `TerminalScreenReader` 协议（只读：可见行文本、光标行、是否处于备用屏）。2b 会用 SwiftTerm 实现它，本步只给测试用的假实现。

## 2 · 插件协议与 5 个标准插件（契约 §4）
1. 先写 `TerminalSessionPlugin` 协议，再写 `TerminalSessionPlugins.standard`。
2. 5 个插件：
   - `ActivityDetector`
   - `TitleResolver`
   - `DirectoryTracker`
   - `ApprovalHint`
   - `QuotaHint`
3. **逻辑从现有代码搬过来，行为保持一致**，不要重新发明规则：
   - 每个插件开头注明来源文件；
   - App 中同类代码的测试用例，凡是不依赖 AppKit 或 UIKit 的，都移植为 SSHMonCore 测试（原测试保留，P2-05 删除）；
   - 进度文件中列出「来源测试 → 新测试」对照表。
4. iOS `+BridgeAndPreview.swift:243-350` 与 macOS 状态机重复的迟滞逻辑合并为一份。两边有差异时，以 macOS 为准，在进度文件里列出差异和你的取舍。
5. SSHMonCore 中已有的 `TerminalActivityHysteresis`、`TerminalScreenActivityProbe` 在插件内部复用，本步不改它们的公开 API（App 还在用）。
6. 读屏节流：插件声明 `screenProbeInterval`，调度由 2b 的执行器统一负责。本步只用测试驱动 `probeTick` 验证逻辑。

## 3 · `TerminalSplitTree`（契约 §7）
- 实现契约中的全部操作与 `Codable`。
- `neighbor(of:_:)` 按几何位置计算：每个叶子按 ratio 换算出矩形，取方向上重叠最多、距离最近的那个。
- 单测：
  - 分割、删除后焦点转移、比例限定在 0.1…0.9、`equalize`；
  - 四个方向的邻居，含不对称布局；
  - `maxLeaves`；
  - 编解码往返。

## 4 · `TerminalAppearanceStore`（契约 §7）
- 字段、默认值和范围按契约。scrollback 默认 10,000，限定在 1,000…100,000。
- 任一字段变化时 `version` 递增。
- 用新的 UserDefaults 键，前缀 `airtty.terminal.`；旧键不读也不迁移。
- 单测：默认值、范围限定、持久化往返、`version` 递增。

## 5 · `TerminalCheckpointStore` 与 `TerminalCheckpoint`（契约 §6.1–§6.2）
- `state` 先作为不透明的 `Data` 处理。序列化由 P2-03 提供，2b 再接上。
- 文件格式：头部为 magic、`formatVersion`、元数据，后接 `state` 数据。版本不符直接丢弃，不报错崩溃。
- 原子替换写入。iOS 设 `NSFileProtectionCompleteUntilFirstUserAuthentication`，两端都设 `isExcludedFromBackup`。
- 单测：往返、原子性（写入中途失败时旧文件仍完整）、版本不符丢弃、删除、`all()`。

## 6 · 有界输出与重连期间的输入排队（契约 §1 规则 3、P1 Q40）
1. `TerminalOutputCoalescer` 增加高水位背压：
   - 新增 async 等待接口：在途字节超过高水位（2 MiB）时挂起，降到高水位以下才恢复；
   - 不得轮询；
   - 现有同步接口保持不变（App 还在用）。
2. 把 Q40 的输入排队下沉为一个类型，例如 `TerminalReconnectInputQueue`：
   - 上限 64 KiB；
   - 续上同一会话（`resumed == true` 且 `ptySessionID` 不变）时，按原顺序补发；
   - 其他情况（新 shell、续接失败后新开的会话、`shellReplaced`）一律丢弃，并返回需要提示用户的结果。
   规则以 macOS 现有实现为准，iOS 实现有差异时列出。
3. 单测：
   - 背压：消费方停止时，生产方挂起；在途字节始终不超过上限；
   - 排队：满额、补发顺序、各种丢弃条件。

## 硬性要求
- Swift 6 严格并发；每个 Swift 文件不超过 500 行，按职责拆分，禁止 `+Part2` 这类机械拆分。
- 不得轮询，不得用 `sleep` 等待；不得用 `try?` 吞掉决定结局的错误。
- 不新增依赖，不 commit。
- `scripts/check-unwired-hooks.sh` 必须通过。本步不加 UI。

## 验收（写进 `docs/refactor/cards/P2-02.result.md` 的「2a」一节）
1. 新增类型清单，每个类型注明对应的契约小节和来源文件。
2. 「来源测试 → 新测试」对照表；行为差异与取舍。
3. 测试命令与输出摘要：
   - `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02a-spm`
   - `./scripts/check-unwired-hooks.sh`
4. 给 2b 的交接：2b 需要把哪些地方接到 SwiftTerm（`TerminalScreenReader` 的实现、`state` 的序列化、插件调度）。
5. 质询与未完成项。
