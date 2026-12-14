你是 Codex，执行 AirTTY 重构任务 **P2-02b-2：按键编码、OSC 9;4 进度、控制权与输入提示**（P2-02b 拆分的最后一张）。P2-02b-1a（连接层有序事件，已冻结 Connection 接口）与 P2-02b-1b（`TerminalSessionCore` 本体、存档与冷恢复）已提交。本卡只消费 2b-1a 冻结的事件，不改连接层。（卡片审阅后更正，2026-12-12）

**执行方说明**
- HEAD 为本卡的派发提交。不要 commit。
- 允许修改：`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`、`Packages/SwiftTerm/**`（只限本卡第 1、2 项）、`Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`、SwiftTerm 对应测试、`docs/refactor/cards/P2-02.progress.md`、`P2-02.result.md` 的「2b-2」一节。
- **不得修改** `App/**`、`Connection/**`、契约。构建目录用 `.build/p2-02b2*`。

## 先读
1. 契约 §2（事件表：`controlChanged(AirTTYPTYControlState)`、`controlDenied(reason:)`、`.input(.discarded/.queueFull)`）、§3（控制权、回放与缺口约束）、§3.1、§4。
2. `P2-02.result.md` 的「2b-1a」「2b-1b」与其交接。

## 1 · 按键编码（契约 §3.1）
- 公开、平台无关的 `TerminalKeyEvent` 与 `Terminal.encode(_:) -> [UInt8]`：由现有 `KittyKeyboardEncoder` 与 `MacTerminalView.keyDown` 中按模式编码的逻辑（应用光标键、Home/End、功能键、修饰键）**搬出**组成。旧视图本卡不改，P2-05 / P2-06 平台接线时改为调用它并删除旧路径——在结果中列出旧路径的位置，交给 P2-05 / P2-06。修改 `TerminalParseEvent`、`TerminalEventCollector` 前须确认 P2-04 已释放这些文件（见 `cards/ACTIVE.md`）。
- Core：`send(.key(_))` 在解析队列上调用 `Terminal.encode` 后写入 transport。

## 2 · OSC 9;4 进度
- `TerminalParseEvent` 增加 `.progress(Terminal.ProgressReport)`（OSC 9;4，事件收集器实现 `progressReport`）。Core 映射为 `TerminalSignal.progress(state:percent:)`；2a 中 `ActivityDetector` 保留的进度处理接上此信号，无法到达的代码删除。
- 测试：编码结果与 `MacTerminalView` 现有行为逐项一致（普通/应用光标、Kitty 各标志、修饰键组合）；`.progress` 往返。

## 3 · 控制权与输入提示（契约 §3）
- `controlChanged` → `state.controlRole`；`controlDenied(reason:)` → `.denied(reason:)`；`.input(.discarded(bytes:))`（宿主 `inputDropped` 与 Q40 丢弃都走这一条，2b-1a 保证每次丢弃只来一次）→ `.discarded(bytes:)`；`.input(.queueFull)` → `.queueFull(bytes:)`。都是一次性 `state.inputNotice`。
- Core 保留 `role`、`writeMode` 并派生 `canWrite`（契约 §2「初始控制状态与可写判定」）：`canWrite == false` 时 `send`、`paste`、自动应答不写入，只给 `.denied` 提示；shared 下的旁观者可写。
- 补齐控制权与回放组合的测试：回放期间收到 `controlChanged` 与 `controlDenied` 仍正常更新角色与提示（它们不是终端输出的副作用）；回放期间的终端应答不写回（2b-1b 已实现，此处回归）。
- 2b-1 的 Core 在本卡合入之前不得接入生产平台；本卡合入后，结果中写明「可接入」。

## 4 · 测试与验收
- 编码与 `MacTerminalView` 现有行为逐项一致；`.progress` 往返并驱动 `ActivityDetector`。
- exclusive 旁观者与 shared 旁观者各测 send、paste、自动应答与排队输入；exclusive 旁观时输入被拒且有提示；宿主 `inputDropped` 与 Q40 丢弃各产生恰好一次提示（不重复）；控制权切换后可再次写入。
- 命令：
  - `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b2-spm`
  - `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b2-swiftterm`
  - `./scripts/check-unwired-hooks.sh`
  - `./scripts/test-all.sh`

## 硬性要求
- Swift 6 严格并发；每个 Swift 文件不超过 500 行，按职责拆分，禁止 `+Part2` 式机械拆分。
- 不得轮询，不得用 `sleep` 等待，不得用 `try?` 吞掉决定结局的错误。不新增依赖，不 commit。
- 不在 Core 里新增第二份输入排队、第二个重连循环或第二条字节路径。

## 结果（写进 `P2-02.result.md` 的「2b-2」）
1. 新增与修改的类型，各注明契约小节。
2. 测试命令与输出摘要。
3. 交给 P2-04/P2-05/P2-06：旧视图按键编码位置（P2-05 / P2-06 改为调用 `Terminal.encode` 后删除）、`controlRole` 与 `inputNotice` 的界面呈现。
4. 质询与未完成项。

## 契约 §13/§14 新增职责（2026-12-14 冻结，执行方 agy）
按 `cards/P2-00-interface.md` §14.2 / §14.3 合并：本卡另负责 §13.1 ① Core `requestControl()` 与 `writeMode/canWrite/controllerDeviceName`、§13.3 ③ 搜索导航、§13.4 ④ 引擎配置、§13.6 ⑥ 共享语义与 `deliver`、§13.7 ⑦ 输入跟随（粘贴等同键盘，见 §14.4-3）。SwiftTerm 白名单按 §14.2 扩大，仅限这些能力。依赖：2b-1b-ii 与 Q1/Q2 卡合入。
