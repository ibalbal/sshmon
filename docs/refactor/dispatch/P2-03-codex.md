你是 Codex，执行 AirTTY 重构任务 **P2-03：SwiftTerm 分叉——解析线程、`TerminalStateGuard` 短锁、渲染拷贝、终端状态存档与恢复**。

**执行方说明**
- HEAD 为本卡的派发提交。工作区里另有 P2-01、P2-02a 两张卡在**同时**执行，文件集互不重叠。不要 commit。
- 允许修改：`Packages/SwiftTerm/**`（Sources、Tests、`UPSTREAM.md`）、`docs/refactor/cards/P2-03.progress.md`、`P2-03.result.md`、`docs/refactor/phase-2-evidence/p2-03-*`。
- **不得修改**：`App/**`、`Packages/SSHMonKit/**`、契约 `docs/refactor/cards/P2-00-interface.md`。契约有疑问时写进 progress 文件的「质询」一节，按你认为最合理的方式继续，不要停下等待。
- **本卡只新建能力，不改现有视图的行为。** `MacTerminalView`、`AppleTerminalView`、iOS `MobileTerminalView` 仍在主线程调用 `feed`，必须照常工作。现有 SwiftTerm 测试和 App 的终端测试都要保持通过。committed-viewport 机制和 CoreGraphics 路径留到 P2-04 删除，本卡不动。
- 构建目录用 `.build/p2-03*`。
- A、B、C、D 四组可以拆给子代理并行，但 A 的公开类型须先由主代理写好；同一时间不得有两个子代理编辑 `Terminal.swift`。

## 先读
1. `docs/refactor/cards/P2-00-interface.md`：§0（裁定 T1/U2、U1）、§1（三线程与锁的规则，尤其规则 2）、§4（`TerminalSignal`，你提供它的数据来源）、§5.1、§5.3、§6.1、§9.1。
2. `Packages/SwiftTerm/UPSTREAM.md`（分叉已有的改动）。
3. 现有代码：
   - `Terminal.swift`：`feed`、`TerminalDelegate`、`userScrolling`、第 5959 行同步输出超时用的 `DispatchQueue.main.asyncAfter`；
   - `Buffer.swift`：裁行与 `yDisp`/`yBase`；
   - `BufferLine.swift`、`CircularList.swift`；
   - `AppleTerminalView.swift` 中的 `captureCommittedViewport`（了解现有的脏行与门控逻辑，可以借鉴，但不要改它）。

## A · 线程模型与 `TerminalStateGuard`（契约 §1 规则 2、§5.1）
1. **去掉引擎对主线程的假设**：
   - `Terminal`、`Buffer`、解析器内部不得使用 `DispatchQueue.main`、`MainActor` 或依赖调用线程。
   - 同步输出超时（第 5959 行）改为由调用方驱动：引擎暴露截止时间，持有方（旧视图或新解析线程）负责到时调用。旧视图的行为保持不变。
   - 列出审计到的全部此类假设，以及各自的处理方式。
2. `TerminalStateGuard`：
   - 用 `OSAllocatedUnfairLock` 保护 `Terminal`。
   - 区分「缓冲区内容」和「视口标量」两类状态。解析线程是内容的唯一写者，自己读时可以不持锁；视口标量（`yDisp`、`userScrolling`、选择、搜索高亮）的读写一律持锁。
   - 不能用类型系统强制的规则，用 `precondition` 或 debug 断言守住，并写成文档注释。
3. **分片解析**：提供 `feed(_:budget:) -> consumed`。
   - 预算为时间（2 ms）与字节（64 KiB）两者先到者；时间每处理若干字节检查一次。
   - 解析器的状态在两片之间保持，可以在任意字节处切开，包括转义序列和 UTF-8 的中间。
   - 每片结束时释放锁。
4. **解析事件**：提供 `TerminalParseEvent`（公开枚举），覆盖：
   - 标题、OSC 7 目录、OSC 133 标记、备用屏切换、同步输出开始与结束、响铃；
   - **需要回写 PTY 的应答**（DA、DSR、Kitty 键盘查询等 `send`）；
   - OSC 52 剪贴板、OSC 777/9 通知、尺寸变化。

   在解析线程上，通过一个不依赖 UI 的 `TerminalDelegate` 实现收集这些事件，每片结束后取出。P2-02b 把它们映射成 `TerminalSignal`，应答写回 transport。旧视图的 delegate 路径不变。
5. 测试：
   - 任意切片位置（逐字节、随机切片）解析的结果，与整块解析完全一致。用多种真实输出做语料：vim、htop、Claude Code、`ls --color`、中文、emoji、宽字符。
   - 应答不丢、不重复。

## B · 渲染拷贝（契约 §5.1）
1. `BufferLine` 增加单调递增的 `contentGeneration`。任何改动行内容的路径都要递增，包括 erase、insert、delete、reflow、裁行复用。在 progress 中列出所有写入点。
2. `TerminalRenderSource.copyFrame(into:) -> Bool` 与 `TerminalRenderFrame`、`TerminalFrameLine`（字段按契约）：
   - 持锁只拷贝 `contentGeneration` 变化过的行；
   - 行的 `identity` 在内容变化时更新；
   - 包含上下各 1 行余量；
   - 没有任何变化时返回 false。
3. **DEC 2026 门控放在拷贝端**：同步输出进行中时返回 false；结束或超时（150 ms，沿用现值）后再拷贝一次。
4. 测试：
   - 用 Thread Sanitizer 跑：一个线程持续分片 feed，另一个线程以 120 Hz `copyFrame`，拷贝出的每一帧都是某个完整切片之后的状态（不得出现半行或撕裂）；
   - 脏行正确：未变的行不拷贝，变化的行必拷贝；
   - DEC 2026 门控。

## C · 滚动状态（契约 §5.3）
1. `TerminalScrollState`：`topLine`、`bottomLine`、`isUserScrolling`、`unseenLinesBelow`、`scrollbackLimit`。
2. 视口操作 API（主线程调用，持锁，≤ 0.5 ms）：`scroll(.lines/.pages/.toBottom/.toLine)`，以及设置选择范围。
3. **满缓冲不漂移**：用户滚离底部后，缓冲区已满、旧行被裁掉时，`topLine` 同步减去裁掉的行数，视口内容保持不变。
4. `unseenLinesBelow`：滚离底部后累计新增的行数，回到底部时清零。
5. 测试（契约要求的硬指标）：
   - scrollback 10 万行灌满后持续输出，视口文字逐帧不变；
   - 在顶部、中部、即将被裁掉的位置各测一次；
   - 备用屏切换时的行为。

## D · 状态存档与恢复（契约 §6.1，裁定 U1）
1. `Terminal.serializeState() -> Data` 与 `Terminal.restoreState(_:) throws`，第 1 版内容为：
   - 主屏与备用屏、scrollback、光标与保存的光标、模式（DECSET 全集中引擎持有的部分）、字符集、制表位、滚动区域、标题栈；
   - 行内属性按游程编码，含颜色与 OSC 8 超链接；
   - **不含图片**（Sixel、Kitty 图形）。恢复后图片位置为空白。

   整体用 LZFSE（Apple `Compression`）压缩，头部带格式版本号。
2. 序列化在解析线程上执行：内容部分不持锁读取，只有读取视口标量时短暂持锁（契约 §1 规则 2）。
3. 单个会话不超过 32 MiB；超出时从最旧的 scrollback 开始截掉，并在结果中标明截掉的行数。
4. 测试：
   - 往返一致：恢复后逐格比较（字符、宽度、属性、超链接），并比较模式与光标；
   - 恢复后继续 feed 同一段后续输出，结果与不中断时一致。语料至少包括 vim 备用屏中途、shell 提示符、Claude Code 界面；
   - 版本不符时抛错，不崩溃；
   - **性能**（release 构建，在 progress 中报告实测数字）：10 万行 scrollback 序列化 ≤ 50 ms；1 万行恢复 ≤ 40 ms；存档大小。

## E · 性能基准（给 P2-08 预先测量）
在 SwiftTerm 测试中加一个基准（默认跳过，用环境变量开启）：以 50 MiB 的真实日志分片 feed，报告：
- 吞吐；
- 单片最长持锁时间与 P99 持锁时间；
- 同时以 120 Hz 执行 `copyFrame` 时的拷贝耗时 P99。

## 硬性要求
- Swift 6 严格并发；新增的 Swift 文件不超过 500 行，按职责拆分，禁止 `+Part2` 这类机械拆分。`Terminal.swift` 这类既有大文件只许减少行数，新逻辑放进新文件。
- 不得轮询，不得用 `sleep` 等待；不新增依赖；不 commit。
- 更新 `Packages/SwiftTerm/UPSTREAM.md`，逐条记录分叉改动。

## 验收（写进 `docs/refactor/cards/P2-03.result.md`）
1. 新增的公开 API 清单，每项注明对应的契约小节。
2. 主线程假设的审计清单与处理方式；`contentGeneration` 的写入点清单。
3. 测试命令与输出摘要：
   - `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-03-spm`
   - 同一命令加 `--sanitize=thread`，只跑并发相关的测试
   - `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh`（证明现有视图行为未变）
4. D、E 的性能实测数字，原始输出放到 `docs/refactor/phase-2-evidence/p2-03-bench.txt`。
5. 给 P2-02b 与 P2-04 的交接：解析线程怎样驱动 `feed(_:budget:)` 与同步输出截止时间；`TerminalParseEvent` 怎样映射到契约 §4 的 `TerminalSignal`；渲染线程怎样调用 `copyFrame`。
6. 质询与未完成项。
