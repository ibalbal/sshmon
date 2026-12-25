# TERM-size-A · 已实现，待审查

卡片要求一个尺寸提交入口，成功后按当前输出头记录实际应用值，并沿用 `outputGeneration` 的边界切分来宣告。
实现把尺寸边界放在会话上，附着只记住自己已经宣告到哪一版。创建时的尺寸在第一条输出字节前宣告；之后的提交即使没有新字节也立刻宣告。同一偏移只留最后一次。尺寸边界与代次边界落在同一偏移时，顺序是 `outputSize`、`outputGeneration`、随后的字节。
代价是每个附着多记一个已确认的尺寸版本，以及 `Handle` 不能改时用类型断言读取实际应用值。没有做「逐字节按产生时尺寸」；契约已裁定终点线与本机终端相同。

## 唯一入口

`Session.CommitSize`（`mesh/ptyhost/size.go:159`）是会话权威尺寸的唯一修改入口。它先按平台换算，拒绝 `cols < 2` 或 `rows < 1`，在 `sizeMu` 内调用 `Resize` 或 `RefreshSize`。成功后读取句柄报告的实际值，在 `s.mu` 内写入当前 `totalBytes` 处的边界并唤醒全部附着。失败返回原错误，打 `pty size commit failed` 日志，不改边界。`ErrPTYSizeDeferred` 原样返回，不记失败日志：意图已留在句柄上，重连后的成功提交才发布。尺寸与上一边界相同仍执行 PTY 调用（刷新要发 SIGWINCH / window-change），不追加边界、不发 `outputSize`。

创建时的初始边界由 `newSession`（`create.go:263–266`）按启动器已经应用的值记在偏移 0，`sizeRevision` 从 1 开始。之后的变化只走 `CommitSize`。

提出方：`inputResize`（`attach_input.go:126–134`）在 controller 或 shared 可写附着上调用；只读旁观者只更新自己的 `a.cols` / `a.rows`。非续接的 controller 附着（`attach.go:117–122`）在打开响应前提交，硬失败则结束这次附着并返回错误。认领控制权（`arbitration.go:260–269`）先提交再发 presence。续接刷新（`pump.go:41–49`）用附着自己的有效尺寸，否则用会话尺寸，以 `refresh=true` 提交。SSH 重连（`stream_pty_ssh_open.go:259–269`）在新 shell 启动前提交，使新字节落在新尺寸之后。

## 删除与替换

没有按名字删除的导出符号。去掉的是提交前直接改权威尺寸、吞掉 ioctl 错误，以及 SSH 在未成功时当成已应用。

- `inputResize`、`finishAttachmentOpenLocked`、认领控制权不再在应用成功前写入 `s.cols` / `s.rows`。权威值只在 `recordSizeLocked`（`size.go:55`）和 `newSession` 的初始边界里写。
- 去掉 `_ = s.pty.Resize`、`_ = s.pty.RefreshSize`。失败从 `CommitSize` 返回。
- 去掉 `h.size.Swap` 那种发送前去重。已应用尺寸放在 `sshCorePTY.applied`；断线时 `Resize` / `RefreshSize` 保存意图并返回 `ErrPTYSizeDeferred`，不再返回成功。
- 重连不再在 `CommitSize` 之外直接 `WindowChange`。`openSSHPTYLeg` 不再自己启动 shell，启动移到 `(leg *sshPTYLeg) start`（`stream_pty.go:68`）。

```sh
rg -n '_ = s\.pty\.Resize|_ = s\.pty\.RefreshSize|h\.size\.Swap' mesh/ptyhost mesh/connsvc
```

上述命令零命中。`s.pty.Resize` / `s.pty.RefreshSize` 只出现在 `CommitSize`。

## 行为对照

| 原行为 | 新位置 | 验证 |
| --- | --- | --- |
| 创建 PTY 时使用请求尺寸，不足则 80×24 | `create.go:138–143` 归一，`create.go:81–92` 读取启动器实际值，`create.go:263–266` 记偏移 0 | `TestObserverReceivesOutputSizeBeforeFirstData`、`readSSHPTYStart` 期望 80×24 |
| controller / shared 的 resize 改 PTY；只读旁观者只记自己的视口 | `attach_input.go:114–136` | `TestSharedWritersSeeOneSizeSequenceAndReadOnlyObserverDoesNot` |
| 认领控制权时把新控制者的尺寸应用到 PTY，并通知在场附着 | `arbitration.go:234–269`；presence 在提交之后 | `TestMultiAttachClaimControlHandoffAndResizeAdoption` |
| 续接的控制者在补发完附着时已有的字节后刷新尺寸，尺寸不变也要发 SIGWINCH | `pump.go:39–49`，`RefreshSize` | `TestSSHCoreHostedReplayRefreshAndClose` 两次 window-change 均为 100×32；第二次尺寸未变，不再多一条 `outputSize` |
| SSH `window-change` 发送成功才算提交；断线期间的意图在重连后提交 | `stream_pty_reconnect.go:176–198`，`stream_pty_ssh_open.go:259–275` | `TestSSHPTYResizeWhileDisconnectedPublishesAfterReconnect`：断线期间 ping 前没有 `outputSize`，重连后 110×28 在问候长度处，新 shell 的 pty-req 同为 110×28 |
| 换 shell 后再有输出 | `ReplaceShell` 不清理尺寸边界；重连先 `CommitSize` 再 `leg.start` | `TestSizeAndGenerationAtSameOffsetAnnounceSizeFirst` 断言边界不变；`TestSSHPTYReconnectAndAdminClose` 换代后新问候仍按原尺寸 |
| 环形缓冲丢掉旧输出时丢掉对应元数据 | `ring.go:100`、`ring.go:117` 调用 `trimSizeBoundsLocked` | `TestOverflowResetAnnouncesSizeBeforeRecoveryAndBoundsEvict` |
| Windows ConPTY 超过 32767 的轴截断后再创建或调整 | `clampConPTYSize`（`size.go:32`），`process_windows.go:116–123`、`314–318`；发布值来自 `AppliedPTYSize` | `TestClampConPTYSizeAndCommitPublishesAppliedValue`。本机是 macOS，未跑真实 ConPTY |
| 附着打开响应不含网格尺寸；presence 带 cols/rows | 响应仍不含尺寸（`attach.go:125–138`）。presence 的 cols/rows 标明只供列表（`arbitration.go:163–165`） | 帧序测试改为先读 `outputSize`。Swift 网格未改 |
| 溢出时把落后的读者对齐到仍在缓冲里的偏移，再发恢复序列 | `pump.go:289–322`：`overflow_reset`、该偏移的尺寸、代次、恢复字节 | `TestOverflowResetAnnouncesSizeBeforeRecoveryAndBoundsEvict`；`TestManagedPTYSessionDetachedOverflowAlignsBoundaryAndForcesRefreshSize` |

用户可见的新行为：

- 唯一旁观者在第一条数据前收到起始游标处的 `outputSize`（`TestObserverReceivesOutputSizeBeforeFirstData`）。
- controller 把 94×37 再改为 100×30 时，每个附着都在该偏移收到；相同尺寸的 resize 之后紧接的 ping 得到 pong，中间没有 `outputSize`（`TestControllerResizeReachesEveryAttachmentAndSkipsUnchanged`）。该测试在字节已经读完后调整，覆盖静默期立即宣告。
- 从偏移 0 回放时先给 80×24 和 `AAAA`，再在偏移 4 给最后一次尺寸 100×30。同一偏移上先提交的 94×37 被覆盖，迟到的读者看不到它。
- 冷恢复从存档偏移续接时，宣告的是该读者游标处的尺寸。`TestSSHCoreHostedReplayRefreshAndClose` 的第二次回放在 `detached\n` 结束处切开，先给 100×32 再给 `live`。`checkPTYOutputGen` 若在代次前遇到 `outputSize`，要求它的 `atOffset` 等于这次读取的游标。
- 没有输出就退出的会话不先发创建尺寸。创建尺寸的版本在附着时已经确认，`needsSizeLocked`（`size.go:136`）要等有字节、读者已经宣告过别的尺寸，或之后又有一次提交。`TestMultiAttachQUICBufferedStreamTeardownNoLeak` 因此仍以 exit 为第一帧。
- 协议：`{"type":"outputSize","cols":94,"rows":37,"atOffset":0}`，`atOffset` 含 0 也编码。严格解码要求 `cols >= 2`、`rows >= 1`、`atOffset` 必填（`pty_control.go:236`）。能力名 `pty.outputSize` 紧跟 `pty.outputGeneration`（`control_protocol.go:103–104`，`peer_control.go:194–195`）。`conn/wire_pty.go:19,28` 是契约别名。

## RED → GREEN

RED 记在实现 pump 之前。当时唯一旁观者的第一条数据没有尺寸帧：

```text
cd /Users/y/data/ios/sshmon-wt/term-size-a/mesh && go test ./ptyhost/ -count=1 -timeout 60s -run TestObserverReceivesOutputSizeBeforeFirstData
--- FAIL: TestObserverReceivesOutputSizeBeforeFirstData (0.00s)
    size_test.go:40: data "hi" arrived before outputSize
```

该失败行号属于当时的测试文件。当前同名测试在下面的门禁里通过。本轮没有把实现撤掉再复跑 RED。

GREEN 是两份 `--only` 门禁。脚本把 `--only` 记为 PARTIAL：所选步骤全部通过，未跑的 Swift、App、iOS 步骤不计入。没有设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`。`TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/airtty-app-term-size-a`。两份结论都是 PARTIAL，退出码 0，源码一致性为一致。

- `./scripts/test-all.sh --only standards`
  - 摘要：`.build/test-all/20261224-231355-24376/summary.txt`
  - apple-standards、data-isolation、unwired-hooks、go-file-size 均为 PASS。Go 非测试文件 397 个，69 个既有例外。
- `./scripts/test-all.sh --only go`
  - 摘要：`.build/test-all/20261224-231426-34642/summary.txt`
  - `go vet ./...` PASS。
  - `go test -count=1 ./...`：2141 通过，0 失败，2 跳过，4 个包没有测试。
  - `go test -race`（ptyhost、connsvc、netd、conn、sshcore）：1238 通过，0 失败，1 跳过。
  - required-tests 中三个 Go 用例 PASS。Swift 与 macOS 必跑项因步骤未选而 NOT-EVALUATED。

跳过项是既有的：`TestConnScripts` 指向 `scripts/e2e/selftest.sh`；`TestChildDaemonProcess` 是单实例测试的子进程。失败用例 0。尺寸提交失败的测试会打出预期的 `WARN pty size commit failed`。

## 改动文件

新增：

- `mesh/ptyhost/size.go`
- `mesh/ptyhost/size_unix.go`
- `mesh/ptyhost/size_windows.go`
- `mesh/ptyhost/size_test.go`
- `mesh/proto/pty_output_size_test.go`

协议、能力与黄金文件：

- `mesh/proto/pty_control.go`
- `mesh/proto/control_protocol.go`
- `mesh/conn/wire_pty.go`
- `mesh/conn/testdata/contract/p2-11/hello.response.json`
- `mesh/conn/testdata/contract/p2-11/hello.response.degraded.json`
- `mesh/conn/testdata/contract/p2-11/peer.hello.response.json`
- `mesh/conn/testdata/contract/p2-09/hello.response.providerMissing.json`
- `mesh/connsvc/peer_control.go`
- `mesh/connsvc/peer_control_test.go`

会话与 SSH：

- `mesh/ptyhost/session.go`
- `mesh/ptyhost/pump.go`
- `mesh/ptyhost/ring.go`
- `mesh/ptyhost/attach.go`
- `mesh/ptyhost/attach_input.go`
- `mesh/ptyhost/arbitration.go`
- `mesh/ptyhost/create.go`
- `mesh/ptyhost/process_unix.go`
- `mesh/ptyhost/process_windows.go`
- `mesh/connsvc/stream_pty.go`
- `mesh/connsvc/stream_pty_ssh_open.go`
- `mesh/connsvc/stream_pty_reconnect.go`
- `mesh/connsvc/stream_pty_hosted.go`

为新控制帧调整读取顺序的测试：

- `mesh/ptyhost/helpers_test.go`
- `mesh/ptyhost/generation_test.go`
- `mesh/ptyhost/session_test.go`
- `mesh/ptyhost/detach_test.go`
- `mesh/ptyhost/close_concurrency_test.go`
- `mesh/ptyhost/input_race_test.go`
- `mesh/ptyhost/input_dropped_test.go`
- `mesh/ptyhost/input_safety_test.go`
- `mesh/connsvc/stream_pty_ssh_test.go`
- `mesh/connsvc/stream_pty_hosted_test.go`
- `mesh/connsvc/stream_pty_restore_test.go`
- `mesh/connsvc/stream_pty_demo_test.go`
- `mesh/connsvc/stream_pty_peer_errors_test.go`

未改 Swift，未改 `Handle` / `StartFunc`，未改 `mesh/conn/WIRE.md`，未新增第 20 份 pty 契约黄金文件。

## 自查

1. 所有权。尺寸边界和 `sizeRevision` 只在会话上。附着的 `ackedSizeRevision`、`announcedCols`、`announcedRows` 是这位读者已经告诉对端的进度，与代次宣告的记法相同，不是第二份权威尺寸。没有进程级注册表，没有为测试开的生产分支。
2. 豁免。`refresh` 沿用原有的「尺寸不变也要发 SIGWINCH / window-change」。`ErrPTYSizeDeferred` 表示此刻没有可调整的 PTY，不是为某一个测试放行。`needsSizeLocked` 是全体附着共用的宣告规则。
3. 对账。没有第二份尺寸缓存再回写。同一偏移的新尺寸直接替换最后一条边界。迟到的读者只看到留下的那一条。
4. 可选依赖。`AppliedPTYSize` 是类型断言。见质询。断言失败时记录的是已经交给 `Resize` / `RefreshSize` 的值。
5. 错误。`CommitSize` 返回 ioctl 错误并写日志。`inputResize` 和认领控制权在硬失败后保持连接：前者不拆流，后者仍发 presence，presence 里的尺寸仍是未改变的权威值。附着打开时的硬失败会结束这次附着并把错误返回给调用方。没有把失败记成成功。
6. 测试。新用例用读帧超时等待事件，不用 `sleep` 排列顺序。SSH 夹具里原有的 `time.After` 仍是「对端没收到」的失败上限。没有为了通过而放宽「尺寸必须在这条数据之前」的断言。
7. 锁。见下一节。`sizeMu` 与 `s.mu` 的顺序固定为先 `sizeMu` 后 `s.mu`。ioctl 不拿 `s.mu`，也不再入 `CommitSize`。

## 锁

- `sizeMu`（`session.go:40–44`，临界区 `size.go:167–193`）。锁内做一件外部调用：`Resize` 或 `RefreshSize`。注释写明这是唯一允许的外部交接，被回调的线程读已应用尺寸时用句柄自己的锁，不等待 `sizeMu`。成功后才拿 `s.mu`，写入边界并 `broadcastLocked`。`broadcastLocked`（`session.go:117–121`）只对每个附着的唤醒通道做一次非阻塞发送，不调用观察者。
- `s.mu` 在 `recordSizeLocked`、`sizeAtLocked`、`needsSizeLocked`、`noteSizeLocked`、`trimSizeBoundsLocked` 内只读写会话和附着自己的字段。
- `unixPTYHandle.ioctlMu`（`process_unix.go:86–99`、`120` 起）在 `TIOCSWINSZ` 期间持有，成功后把实际列行记在句柄上。这是原有的 ioctl 锁；`AppliedPTYSize` 在同一把锁下读取。
- `windowsPTYHandle.mu`（`process_windows.go:319–336`）在 `ResizePseudoConsole` 期间持有。截断发生在加锁之前。

## 质询

- `AppliedPTYSize` 用类型断言，是因为改 `Handle` / `StartFunc` 会碰到白名单外的 netd。句柄不实现该方法时，发布值是提交前已经换算过的请求值。`FakePTY` 不实现它，截断测试用自行实现该方法的句柄。
- `mesh/conn/WIRE.md` 的能力列表没有 `pty.outputSize`。该文件不在本卡白名单内，未改。
- Windows 只验证了纯函数 `clampConPTYSize` 和返回截断值的假句柄。本机不能创建 ConPTY。
- SSH 重连用父 `ctx` 调用 `leg.start`。握手用的 attempt 上下文在走到启动时已经取消。
- `leg.start` 在 `CommitSize` 成功之后失败时，尺寸边界保留；代码把 `applied` 清零并丢掉这条 leg（`stream_pty_ssh_open.go:270–274`）。下一次成功的重连会再次提交当时的意图。
- 创建尺寸在「读者已经追上输出头，且之后没有新的提交」时不占一帧。有第一条数据，或有一次真正改变尺寸的提交时才宣告。这样无输出即退出的会话第一帧仍是 exit。契约写的是「第一个数据字节之前」；没有数据字节时不发这一帧。
- App 仍可能按 presence 的 cols/rows 改网格。本卡不改 Swift。presence 注释已写明这两项只供列表。
- `pty_contract_test.go` 固定 19 份黄金文件，所以没有为 `outputSize` 再加一份。能力集合的变化写进已有的 hello 响应。
- 全量门禁未跑。两份 `--only` 的结论按脚本定义是 PARTIAL，不是整仓 PASS。未提交。


---

## Rework 1（审核缺陷修复 + 对抗复审通过）

按初审与 Codex 对抗审查结论（初始 REJECT：7 P1 / 4 P2）及独立审计（#20 指出 1 P1 + 2 P2），在本 worktree 内完成全部结构性修复、补齐确定性 Go 并发与回归测试，并通过 Codex R3 / R4 / R5 复审（均 **APPROVE，0 P0 / 0 P1**）与最终 Go / 标准门禁。

### 结构性修复对照

1. **P1-1（静默冷恢复 / 空闲旁观者 / 零输出会话立即宣告 `outputSize`）**
   - 删除 `Session.sizeRevision`、`ptyAttachment.ackedSizeRevision` 与 `pump.go` 中 `cursor == s.totalBytes` 的重复分支。
   - `needsSizeLocked`（`mesh/ptyhost/size.go:142-147`）简化为单一条件 `!a.hasAnnouncedSize || a.announcedCols != cols || a.announcedRows != rows`；`runAttachmentPump`（`mesh/ptyhost/pump.go:100-116`）在 `cursor >= rawBase` 处统一先发 `outputSize` 再发 presence / pong / `outputGeneration` / data / exit。
   - 同步更新 `mesh/netd/pty_sessions_multi_test.go:248`（断言首个控制帧为 `outputSize(80, 24, 0)` 后再收 `PTYFrameExit`）、`mesh/ptyhost/clause5_role_test.go`、`mesh/ptyhost/input_race_test.go` 与 `mesh/ptyhost/generation_test.go`。
2. **P1-2（SSH 重连零输出窗口、可取消性与无幽灵换代）**
   - 恢复 `sshcore.StartInteractiveSession` 于 `openSSHPTYLeg`（`mesh/connsvc/stream_pty.go`）内执行，受 `context.AfterFunc(ctx, session.Close)` 保护，删除 `leg.start`。
   - 新增 `Session.CommitReplacedShell`（`mesh/ptyhost/size.go:233-264`）；`reconnect`（`mesh/connsvc/stream_pty_ssh_open.go:244-273`）在 `s.sizeMu` 内原子完成：同步最新 `desiredSize()`（带 `context.AfterFunc` 取消保护的 `WindowChange`）→ `ReplaceShell` → 设置 `leg.gen`/`leg.applied` 并 `h.installLeg(leg)` → 在 `s.totalBytes` 记录尺寸并唤醒附着，全程早于 `runLeg` 泵入任何二代字节。`WindowChange` 或 `ReplaceShell` 失败时直接关闭新 leg，不发布幽灵 `shellReplaced` 或尺寸。
3. **P1-3（`AttachStream` 与 `claim_control` 串行化 + `CommitSize` 失败零副作用）**
   - 提取 `freshAttachWillBeControllerLocked`（`mesh/ptyhost/attach_leg.go`）与 `assignRoleLocked` 共用，统一收口到 `openAttachmentWithSize`（`mesh/ptyhost/attach.go:154-199`）在 `s.sizeMu` 内完成校验、非续接控制者尺寸提交与附着注册；`UpdateShare` 提前至 `s.sizeMu.Lock()` 之前（`mesh/ptyhost/attach.go:103-105`）。
   - `PTYControlClaimControl` 整体纳入 `s.sizeMu`（`mesh/ptyhost/arbitration.go:228-276`），消除与 `AttachStream` / `CommitSize` 的角色-尺寸乱序窗口。
   - 新增 `attachRuntimeError`（`mesh/ptyhost/attach.go:149-152,201-218`），令 `CommitSize` 硬失败时以空 `ErrorCode`（与 `netd/inbound_stream_wire.go:88` 一致）拒绝本次附着，不降级现控制者、不踢掉 `prevLeg`、不发脏 presence。
4. **P1-4（`inputResize` / `refreshPending` 过时控制者与共享写者/延迟意图竞态）**
   - 新增 `commitAttachmentSize`（`mesh/ptyhost/size.go:177-231`），在 `s.sizeMu -> s.mu` 下复核附着有效性与权限，迁移 `attach_input.go:114-137` 与 `pump.go:42-55`。
   - 引入 `sizeIntentSeq` / `sizeCommitSeq`（`mesh/ptyhost/session.go`）及 `att.refreshSizeSeq`：控制者补发期间若有共享写者在线提交或产生 `ErrPTYSizeDeferred` 延迟意图（`size.go:205-221,284-290`），`refreshPending` 不会用旧附着尺寸覆写较新的在线或挂起意图。
5. **P1-5（`sshCorePTY` 撕裂原子与按 leg 去重）**
   - 用叶锁 `legMu` 统一保护 `{desired, lastApplied, leg}`（`mesh/connsvc/stream_pty_reconnect.go:104-174`）；将 `applied` 移至 `sshPTYLeg`，避免重连后或 `WindowChange` 失败重试时误去重（`mesh/connsvc/stream_pty_reconnect.go:219-243`）。
6. **P1-6（导出 `AppliedSizeReporter`、`RefreshSize` 顺序与最小尺寸 `cols >= 2` 收口）**
   - 在 `mesh/ptyhost/handle.go:13-18` 导出 `AppliedSizeReporter`，为 `unixPTYHandle`、`windowsPTYHandle`、`sshCorePTY` 增加编译期断言，由 `appliedHandleSize`（`mesh/ptyhost/size.go:43-50`）统一读取。
   - `unixPTYHandle.RefreshSize` 仅在 `signalWinch()` 成功后才更新 `h.cols, h.rows`（`mesh/ptyhost/process_unix.go:128-146`）。
   - 修复 Windows `conPTYSize`（`cols < 2 -> 80`、`rows < 1 -> 24`），在 Unix/Windows `Resize`/`RefreshSize` 与 SSH `ptyOptions`/`initialLeg`/`PTYFrameResize`（`stream_pty.go`、`stream_pty_ssh_open.go`、`stream_pty_peer_state.go`）统一强制 `cols >= 2 && rows >= 1`。
7. **P1-7（同偏移 A→B→A 冗余边界弹出 + 测试去宽松）**
   - `recordSizeLocked`（`mesh/ptyhost/size.go:75-85`）在同偏移回到前一条边界尺寸时弹出冗余末项。
   - 取消 `mesh/connsvc/stream_pty_ssh_test.go` 中 `readStreamFrame` 静默跳过 `outputSize` 的做法，新增精确帧序校验 `checkPTYOutputGenExact`、`checkPTYOutputSize`，收紧 `generation_test.go` 中仅允许至多 1 条严格解码的 `outputSize`。
8. **OpenSSH 退出竞态修复（由首次立即发 `outputSize` 放大）**
   - `mesh/connsvc/stream_pty_openssh.go:95-108` 捕获 `unlink, err := b.owner.Track(ticketCancellation(terminate))`，在 `<-pty.Done()` 后、`b.Close()` 前调用 `unlink()`（与 `openssh_runtime.go:81,121` 一致），避免进程自然退出后清理 goroutine 调 `b.Close()` 误触发 `host.TerminateIfMatch` 在 `WriteExit` 之前中断 pump。
9. **独立审计 P1 修复（自然退出与 `openAttachmentWithSize` 竞态 + 测试去自旋清理）**
   - `mesh/ptyhost/session.go:166-190`：`readPTYLoop` 在 `s.pty.Wait()` 返回后先在 `s.mu` 下置 `s.exited = true; s.exitCode = code`，再调用 `_ = s.pty.Close()`，随后再执行 `publishLocked`、`exitedTimer` 与 `broadcastLocked`，保证任何因 `Close()` 失败的 `Resize`/`RefreshSize` 在 `s.mu` 下必然观测到 `s.exited == true`（同时加固 `attach.go` 与 `pump.go:48-52`）。
   - `mesh/ptyhost/attach.go:183-199`：`openAttachmentWithSize` 在 `applyAndRecordSizeLocked` 返回后于 `s.mu` 下先校验 `validateAttachOpenLocked`（关闭/关闭中会话仍返回 `ErrSessionClosed`），再仅于 `!s.exited` 时拒绝非延迟错误；并发自然退出继续完成附着并交付 `outputSize`、缓冲输出与 `PTYFrameExit`（保留 OpenSSH `ClassifyExit`）。
   - `mesh/ptyhost/size_test.go`：移除两处无用 `m.now` 钩子，将 `TestConcurrentTakeoverAndRefreshCannotOverwriteNewerSize` 中 `s.mu` 自旋改为 `blockingResizeHandle.notified` 通道同步，并新增确定性回归测试 `TestAttachStreamNaturalExitDuringResizeDeliversOutputAndExit`。

### 删除的符号与静态验证

已彻底删除 `sizeRevision`、`ackedSizeRevision`、`leg.start`、内联 `interface{ AppliedPTYSize() ... }` 类型断言，以及 `appliedPTYSize` 的全部调用方：

```sh
grep -rnE 'sizeRevision|ackedSizeRevision|leg\.start|_ = s\.pty\.Resize|_ = s\.pty\.RefreshSize|h\.size\.Swap|interface\{ AppliedPTYSize' mesh/
# 0 命中
```

### 更新后的锁层次（DAG，无 ABBA 环）

- `Session.sizeMu` → `Session.mu` / `sshCorePTY.legMu` / `unixPTYHandle.ioctlMu` / `windowsPTYHandle.mu`
- `Session.UpdateShare`（获取 `Host.mu`）严格在 `Session.sizeMu.Lock()` 之前调用，不产生 `sizeMu -> Host.mu`。
- `sshCorePTY.legMu` 为叶锁，持锁期间不做任何网络/SSH I/O、不获取 `Session` 锁。

### 新增与收紧的确定性测试

- `mesh/ptyhost/size_test.go`：`TestSilentColdResumeAndIdleObserverReceiveOutputSize`、`TestOverflowResetAnnouncesNonInitialSizeAtAlignedOffset`、`TestConcurrentTakeoverAndRefreshCannotOverwriteNewerSize`、`TestSharedWriterResizeDuringControllerReplayNotOverwrittenByRefresh`、`TestSharedWriterDeferredResizeDuringControllerReplayPreserved`、`TestAttachStreamSerializesFreshControllerResizeAgainstResumedController`、`TestAttachStreamCommitSizeFailureRejectsCleanlyWithoutSideEffects`、`TestAttachStreamNaturalExitDuringResizeDeliversOutputAndExit`
- `mesh/connsvc/stream_pty_ssh_test.go`：`TestSSHPTYReconnectShellStartFailureDoesNotPublishGhostReplacementOrSize`、`TestSSHPTYReconnectAppliesResizeArrivedDuringHandshakeWithoutClobber`、`TestSSHPTYWindowChangeFailureRetriesWithoutFalseDedup`、`TestSSHPTYCancelUnblocksStalledShellStart` + 全部尺寸断言升级为严格 `checkPTYOutputGenExact`
- `mesh/connsvc/stream_pty_resize_test.go`：`TestSSHPTYNormalizesOneColTicketAndIgnoresOneColHandshakeResize`
- `mesh/connsvc/stream_pty_restore_test.go`：断言首轮 resume refresh 后精确收到 `outputSize(100, 32, 23)`
- `mesh/connsvc/stream_pty_peer_host_test.go`：`TestPeerPTYCrossLegReattachPublishesSizeChangedWhileDisconnected` + 跨 leg 精确断言 `outputSize`
- `mesh/netd/pty_sessions_multi_test.go`：`TestMultiAttachQUICBufferedStreamTeardownNoLeak` 显式断言 `outputSize(80, 24, 0)` 先于 `PTYFrameExit`

### Codex 对抗审查记录

- 初审：`docs/refactor/dispatch/TERM-size-A-review-codex.last.md` — REJECT（6 P1, 4 P2）
- R1：`docs/refactor/dispatch/TERM-size-A-r1-review-codex.last.md` — REJECT（2 P1：共享写者与 `refreshPending` 竞态、`AttachStream` 续接控制者角色竞态）
- R2：`docs/refactor/dispatch/TERM-size-A-r2-review-codex.last.md` — REJECT（1 P1：`ErrPTYSizeDeferred` 未递增意图序导致挂起尺寸可能被覆盖；2 P2）
- R3：`docs/refactor/dispatch/TERM-size-A-r3-review-codex.last.md` — **APPROVE（0 P0, 0 P1, 1 项低优先级 P2）**
- R4（`stream_pty_openssh.go` `unlink()` 增量核查）：`docs/refactor/dispatch/TERM-size-A-r4-review-codex.last.md` — **APPROVE（0 P0, 0 P1）**
- R5（自然退出与 `openAttachmentWithSize` 竞态增量核查）：`docs/refactor/dispatch/TERM-size-A-r5-review-codex.last.md` — **APPROVE（0 P0, 0 P1）**

### Rework 1 最终门禁与验证证据

全部使用隔离的 `TEST_RUNNER_AIRTTY_DATA_ROOT="$(mktemp -d /tmp/airtty-app.XXXXXX)"`，未设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR`：

- `./scripts/test-all.sh --only standards`
  - 摘要：`.build/test-all/20261225-201141-68876/summary.txt`
  - 结论：`PARTIAL`，退出码 0，源码一致性：一致；`apple-standards`、`data-isolation`、`unwired-hooks`、`go-file-size` 全部 **PASS**（失败用例 0）。
- `./scripts/test-all.sh --only go`
  - 摘要：`.build/test-all/20261225-201154-73709/summary.txt`
  - 结论：`PARTIAL`，退出码 0，源码一致性：一致：
    - `go-vet`：**PASS**（5s）
    - `go-test`：**PASS**（1m04s）— **2155 通过，0 失败，2 跳过，4 个无测试包**
    - `go-race`：**PASS**（1m00s）— **1252 通过，0 失败，1 跳过**
    - `required-tests`（Go 3 项）：**PASS**（3/3）
- `cd mesh && go test -race -count=1 ./proto/...`：**PASS**（`ok sshmon/mesh/proto 1.592s`）
- `cd mesh && GOOS=windows GOARCH=amd64 go vet ./ptyhost/...`：**PASS**（退出码 0）
- Swift 兼容性基线（`TERM-size-B` 落地前预期表现）：`.build/test-all/20261225-185028-3874/summary.txt`（`swift-swiftterm` 300/300 PASS；`swift-sshmonkit` 1215 通过 / 9 预期失败，均因 Swift 侧尚未接入 `pty.outputSize` 能力与 `case outputSize`）。

### 未完成项与提交前注意

- **两个遗留死文件待提交前删除**：初始实现留下的未跟踪文件 `mesh/ptyhost/size_unix.go` 与 `mesh/ptyhost/size_windows.go`（零调用方，darwin/windows 均可正常编译）因工作区外 `rm -f` 授权弹窗超时 60s 未删除，需在提交 `refactor/term-size-a` 前清理。
- **Codex R3 低优先级 P2 备忘**：`TestAttachStreamSerializesFreshControllerResizeAgainstResumedController` 通过 `s.now` 钩子同步，信号点位于 `sizeMu.Lock` 之前，无数据竞态但仍保留极小调度窗口（非功能缺陷）。
- `mesh/conn/WIRE.md`、Swift 侧变更及全量 direct / MAS 门禁按计划留待 `TERM-size-A + B` 联调时一并完成；本卡未提交、未合并、未改动主仓库 `/Users/y/data/ios/sshmon`。
