你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5c-1：SFTP、监控、exec 统一到连接句柄**（5c 拆成两张卡：5c-1 是数据流，5c-2 是控制面调用方）。

**执行方说明**：本步获准修改 `Packages/SSHMonKit/**`、`App/macOS/**`、`App/Tests/**`。不得修改 `mesh/**`、`Packages/SwiftTerm/**`、`App/iOS/**`（5d）和 P1-00。工作区是干净的（HEAD = 5b-r3 的提交）。
产品尚无正式用户：不兼容旧版本，旧写法直接删除（新建 → 迁移全部调用方 → 删除旧实现，三步做完）。

## 并行说明
P1-03h 同时在本工作区修改 `mesh/**`（删除车道、统一 socket 选项），占用情况见 `docs/refactor/cards/ACTIVE.md`。本卡不得修改 `mesh/**`。如果 `test-all.sh` 中的 Go 门禁或 netd 构建因 `mesh/` 正处于修改中途而失败，单独运行 Swift 包测试和 macOS App 测试作为验收，并在结果中写明 Go 侧失败的具体输出；不要去修 Go 代码。端到端测试如果因 netd 无法构建而做不了，写明原因，由 Claude 在两张卡都完成后补跑。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-05.md` §0 与 §5c
3. `docs/refactor/cards/P1-00-interface.md` §10 Q41（流的结局随流送达）、**Q43**（监控流出错即抛出）、Q44、Q45、**Q47**（文件传输让路）
4. `docs/refactor/cards/P1-05.progress.md` 中 5b-r3 的审查
5. `docs/refactor/BACKLOG.md` 中 `SFTPUploadResumeTests` 时间戳精度那一条（本卡处理）

## 现状（已核实）
- **SFTP**：`SSHSFTPSession+ConnectionAndNavigation.swift` 里有 6 条连接分支：`connect`、`connectNativeSSH`、`connectInProcess`、`connectPeerDirect` ×2、`connectPeerDirectInProcess`，分别落在 `SSHMonSSHMac/SFTP/SSHSFTPClient{,+InProcess,+NativeSSH}.swift`。共享引擎 `SSHMonCore/SFTPClient/SFTPStreamClient` 只能以 `FileHandle` 读写构造，还带有 `livenessCheck`、`onClose` 闭包和 `Process` 管理。
- **监控**：`SSHCoordinator.swift` 在 4 个 runner 中挑选：`SSHMonitorRunner`、`NativeSSHMonitorRunner`、`InProcessSSHMonitorRunner`、`MeshPeerMonitorRunner`，合计 1384 行。exec 还有 `NativeSSHExecRunner`。
- `MonitorHandle.lines` 仍是 `AsyncStream<String>`，结局靠末行 `AirTTYMonitorErrorMessage`。为此连接层多出一套 `makeWireDecoder` / `wireInput`，用来拒收客户端专用的错误码。

## 范围

### A. SFTP：一个引擎，一个入口
- `SFTPStreamClient` 的字节通道改为直接使用 `any SFTPHandle`，构造器变为 `init(handle: any SFTPHandle)`。删除 `FileHandle` 构造器、`livenessCheck`、`onClose`、`errorHandle` 以及 `configureHandleNoSigPipe`（`SO_NOSIGPIPE` 已由传输层保证，见 P1-05 §0.1）。读循环改为 `try await handle.read(maxBytes:)`，结局按 Q41 来自 `read` 抛出的错误或正常 EOF，不再询问进程是否存活。
- App 侧只保留一个入口，`service.openSFTP(target)` 加 `SFTPStreamClient(handle:)`。对端 SFTP 同样用 `AirTTYTarget` 表示，由 Go 侧路由（Q35）。
- 删除 `SSHMonSSHMac/SFTP/SSHSFTPClient*.swift`（6 个文件）。依赖：本卡与 P1-03h（Go 侧删除车道）并行，互不依赖。`SSHSFTPSession*`、`LiveSFTPExternalSyncTransport`、`SFTPEntryRow`、`SSHSFTPPane+ContextMenuAndTransfers` 中对 `SSHSFTPClient` 的使用，改为直接使用 `SFTPStreamClient`。如果确实需要一个 App 专属的薄包装，就放在 `App/macOS/SFTP/`，并在结果中说明理由。
- SFTP 结局展示：`daemonUnavailable`、`daemonRejected`、拒绝（`reason`）和其他错误，都通过 SFTP 面板现有的错误展示途径给出原因，不新增 UI 组件。按 Q44，SFTP 不自动续接。
- `SFTPStreamClient` 的现有测试（续传、limits、背压、零字节上传等）改为用 `FakeSFTPHandle` 或 socketpair 驱动，断言不得放宽。
- **文件传输让路（P1-00 §10 Q47）**：`SFTPStreamClient` 删除现有的 BDP 窗口算法，包括 `ewmaBandwidthBps`、「2.5 倍 BDP」和 4–8 MiB 窗口。改为一个独立的拥塞控制类型（例如 `SFTPDelayController`，单独一个文件，便于测试和日后复用），按 RFC 6817 的 LEDBAT 思路实现：
  - 每个 SFTP 请求从发出到收到响应的往返时间都作为一个样本；基准时延取最近 2 分钟样本的最小值（按分钟分桶保存）。
  - 排队时延 = 当前样本 − 基准；目标 50 ms。
  - 每收到一个响应，窗口按 `gain × (目标 − 排队时延) / 目标 × 本次确认字节 × 块大小 / 窗口` 调整，`gain = 1`。
  - 窗口下限一个块，上限 2 MiB；上传和下载共用同一个控制器。
  - 不使用计时器：只在收到响应时更新。窗口内的在途请求满了就等待下一个响应，不得轮询。
  - 测试用注入的时钟和样本序列，确定性地覆盖：时延低于目标时增长到上限；超过目标时收缩；基准随时间推移重新学习；窗口下限。另加一个集成测试：同一个假通道上，模拟 SFTP 大量传输期间的「交互请求」往返时间，断言排队时延收敛到目标附近。
- **BACKLOG 时间戳问题**：`SFTPUploadResumeTests` 的夹具与上传代码对同一文件的 `modificationDate` 取值精度不同，导致偶发失败。修复方法：让两者共用一个取值函数（引擎内部的同一处 `fstat` 换算），不得在测试里加容差或重试。修完后删除该 BACKLOG 条目。

### B. 监控：Q43，一个 runner
- 按 Q43 修改契约：`MonitorHandle.lines: AsyncThrowingStream<String, Error>`。客户端在内部把 `SM2\t{"kind":"error"}` 转成 `AirTTYConnError` 抛出；`route` 行仍按 WIRE §3.5 分流；正常 `close` 时流正常结束；没有终态就 EOF，抛出 `daemonUnavailable`。删除公开类型 `AirTTYMonitorErrorMessage`。`FakeConnectionService` 和 Fake 监控句柄同步修改。
- 删除 `AirTTYConnectionJSON.makeWireDecoder`、`wireInput`，以及 `AirTTYConnectionErrorCode.init(from:)` 中的条件分支。`daemonUnavailable`、`daemonRejected` 改为**任何**解码都拒收（它们只在客户端产生，不会出现在 JSON 中）。所有解码点统一回到 `makeDecoder()`。同步更新 `ConnectionInvariantTests`。
- 用一个 runner 取代原来 4 个，例如 `MonitorStreamRunner`，放在 `SSHMonCore`，供 iOS 在 5d 复用：
  - 输入是 `service.openMonitor(target, ...)`；
  - 解析行并交给现有的监控数据模型；
  - `setDetailActive` 透传；
  - 流抛错时把错误交给调用方。
- 监控不自动重连（Q41、Q44）。是否在一段时间后再采样，由调用方现有的刷新节奏决定，在结果中写明节奏的来源，不得新增重试循环。
- 删除 `SSHMonitorRunner.swift`、`NativeSSHMonitorRunner.swift`、`InProcessSSHMonitorRunner.swift`、`MeshPeerMonitorRunner.swift`。
- 拒绝或 `daemonRejected` 出现在流中途时，监控停止更新，最后一帧标记为过期（P1-05 §0.3）。只复用现有的「过期」或「离线」展示；没有现成展示就写进「质询」，不要新增。

### C. exec 与 `SSHCoordinator`
- `SSHCoordinator.run(configuration:script:...)` 改为通过 `service.exec`（`ExecHandle`）执行，删除 `NativeSSHExecRunner.swift` 和 `engineMode == .native` 分支。
- `SSHCoordinator` 只依赖 `ConnectionService`，以及「配置 → `AirTTYTarget`」的映射。如果这个映射还没有唯一实现，就在 `SSHMonCore` 中建立唯一的一份。终端已有的映射（`SSHTerminalSession.connectionTarget()`）与它合并，不得出现两份。
- 调用方 `ConnectionController.swift`、`AppModel+ServerManagement.swift`、`AppModel+WorkbenchBotIO.swift` 只改到能接上新的 `SSHCoordinator` API 为止。这些文件里的其他引擎逻辑归 5c-2，本卡不动，在结果中列出留给 5c-2 的点。

### D. 共享映射的唯一性
写进结果：`AirTTYTarget` 的构造点有几处，在哪里。终端、SFTP、监控、exec 必须共用同一个构造函数。

## 硬性要求
- Swift 文件不超过 500 行；Swift 6 严格并发；不新增依赖；不修改系统网络配置；不 commit；不修改 P1-00。
- 不得出现 `Task.sleep`、轮询、固定超时、一次性标志、默认返回值的协议扩展；不得用 `try?` 吞掉会影响结局的错误。
- 以下扫描在 `App/macOS` 和 `Packages` 中必须零命中（注释也算）：
  ```sh
  git grep -n "SSHSFTPClient\|NativeSSHMonitorRunner\|InProcessSSHMonitorRunner\|MeshPeerMonitorRunner\|SSHMonitorRunner\b\|NativeSSHExecRunner\|AirTTYMonitorErrorMessage\|makeWireDecoder\|wireInput\|livenessCheck" -- Packages App/macOS
  ```
- 如果某个被删除的文件中有其他调用方仍在使用的工具函数，要么移到合适的位置，要么写进「质询」，不得为了保住它而留下整个文件。

## 自查（写进结果）
1. SFTP、监控、exec 三者，从打开到结局的完整路径各用一段话描述，并说明错误各在哪里展示。
2. `AirTTYTarget` 的构造点清单。
3. 删除的文件、符号和行数。
4. 留给 5c-2 的点。
5. 还有没有补丁写法？有没有更好的设计？

## 验收
在仓库根目录：
```sh
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh
./scripts/test-all.sh
```
- 已知可以不修：iOS 构建在 5d 之前失败（写明缺少的符号）；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`。
- macOS App 测试必须全部通过。`SFTPUploadResumeTests` 连续跑 20 次都要通过，写法如下，结果写进日志：
  ```sh
  for i in $(seq 20); do swift test … --filter SFTPUploadResumeTests || break; done
  ```
- 端到端：用 `AIRTTY_NETD_KILL_FIXTURE_DIR` 的回环 SSH 夹具，经真实 netd 打开 SFTP，列目录并上传、下载一个文件；再打开一次监控，拿到至少一帧数据。可以写成默认跳过的 XCTest，与 `AirTTYNetdKillTests` 同样处理。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5c-1（Codex）」一节。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05c1-test.log`。
