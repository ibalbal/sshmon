你是 Codex，执行 AirTTY 重构任务 **P1-05 5f-r：netd 状态变化统一发布 + App 端合并状态读取**。这是 5f 唯一的一轮返工（用户 2026-12-12 裁定）。

**执行方说明**
- HEAD 为本卡的派发提交，工作区干净。不要 commit。
- 允许修改的范围：
  - `mesh/netd/**`、`mesh/ptyhost/**`、`mesh/connsvc/**`（只限删除 `LocalPTYCreated` 钩子）；
  - `App/macOS/Mesh/**`、`App/Tests/**`；
  - `scripts/go-file-size-allowlist.txt`，只允许减少；
  - `docs/refactor/phase-1-evidence/p1-05fr-*`、`docs/refactor/cards/P1-05.progress.md`、`docs/refactor/cards/P1-05.result.md`。
- 契约不变：Q51 的事件格式和语义一律不改，不得修改 P1-00，不得修改 golden。
- 构建目录统一放在 `.build/p1-05fr*`，测试结束后删掉用完的 xcresult。
- Go 和 Swift 两部分的文件集不重叠，可以拆给子代理并行执行。

## 问题（Claude 审查 5f 阶段二，见 `P1-05.progress.md`）
1. **发布点分散**：netd 中有约 45 处手动调用 `publishDaemonStatusChange()`，每个变化点都要自己记得调用。以后新增变化点时很容易漏掉，也有地方在没有变化时照样发布，例如 `onDirectReady`、`daemon.go` 中「`updatePeerLinkMeta` 返回 false 时补发」。
2. **本机 PTY 计数是旁路观察**：现在用 `statusObservedPTY` 包装句柄，加 connsvc 的 `LocalPTYCreated` 钩子，再加 `lastActivePTYCount` 自己记账，才能知道 PTY 数量变了。这是补丁写法：PTY 的增删本应由 `ptyhost` 自己通知。
3. **App 端不合并读取**：每个对端每次 keepalive 回 pong（约 12 秒一次）都会发出 `daemonStatus`。`MeshDaemonController` 每收到一个新 revision 就整份读取一次状态，事件一密就会排队连续读取。

## A · Go：状态变化只在一处判断、一处发布（按字段比较，不做整份拷贝）
1. **netd 自有状态**（受 `stateMu` 保护、会进入 `BuildStatus` 的字段：identity 的 SelfPolicy、session、selfNAT、homeRelayID、relayRegions、netPrefs、peers、peerMeta、peerKeyConflict、myShares、receivedGrants）：
   - 新增唯一的写入口：`func (d *Daemon) updateState(fn func(tx *stateTx))`。它加 `stateMu` 写锁执行 `fn`，解锁后，若事务中有任一字段真的变化，就发布一次。一个事务最多发布一次。
   - `stateTx` 只提供有名字的 setter，例如 `SetPeerLink(id, link, addr)`、`SetPeerRTT(id, ms, at)`、`ReplacePeers(list)`、`SetSession(...)`、`SetMyShares(...)`。每个 setter 只比较自己写的那个字段：新值等于旧值就不标记变化。
   - 高频的单值更新（RTT、链路类型、地址）比较开销是 O(1)。整表替换（对端列表、分享列表）只在替换那一刻比较这一张表。**不得**拷贝或比较整份状态，不得用哈希取样或阈值。
   - `stateTx` 所在文件之外，**不得写这些字段**（包括赋值、`delete`、对 map 元素或 `peerMeta` 指针成员赋值），读取不受限制。
   - 不进入 `BuildStatus` 的字段（`punchPeers`、`peerPubByID` 等）照旧直接在 `stateMu` 下读写，不经过 `stateTx`。
   - 各处删除手动的 `publishDaemonStatusChange()`。`updatePeerLinkMeta` 这类函数改为在事务里调用 setter，不再返回「是否变化」。
2. **不受 `stateMu` 保护的来源**，各自在唯一的变更点通知一次，并且只在值真的变化时通知：
   - `signalConnected`、`hibernated`（atomic）：各保留一个 setter；
   - `activeConns`（`connMu`）：只在 `installActiveConn` 和 `evictConnEntry` 两处通知；
   - magicsock、portmapper、本机端口转发：各保留一个「状态已变」回调；
   - **ptyhost**：`ptyhost.Host` 在会话加入或移除的唯一位置调用一个变更回调，由 netd 接到发布函数上。删除 `statusObservedPTY`、connsvc 的 `Hooks.LocalPTYCreated`、`noteActivePTYCount`、`lastActivePTYCount` 和 `ptyStatusMu`。
3. **强制约束**：新增一个 Go 测试，用 `go/parser` 扫描 netd 包的非测试文件，满足以下两条，否则失败：
   - 第 1 条列出的字段，只能在 `stateTx` 所在文件中被写入；
   - `publishDaemonStatusChange` 只能被第 1、2 条列出的入口调用（白名单写在测试中，每条注明来源）。
4. **测试**：
   - 每类来源各一条：发生真实变化时恰好发布 1 次；写入相同的值时发布 0 次。一个事务改多个字段，也只发布 1 次。
   - 基准：200 个对端时，`SetPeerRTT` 单次事务的耗时和分配次数（目标是 0 次分配），以及 `ReplacePeers` 的耗时，结果写进进度文件。
   - 现有 netd、connsvc、ptyhost 测试全部通过，并加 `-race` 跑一次。

## B · Swift：App 端合并状态读取
- `MeshDaemonController`：同一时间最多只有一次状态读取在进行。读取期间收到新 revision，只记一个「需再读」标记；当前读取结束后，若标记为真，就清除标记再读一次。
- 不用定时器、去抖延时或 `sleep`。
- 链路变化时的读取（bootstrap）也走同一个读取入口，不另写一条路径。
- 测试：读取被挂住期间连续送入 50 个 revision，最终总共只读取 2 次，并且最后一次读到的是最新状态。现有 Q51 的直装版和 cbridge 双轨测试继续通过。

## 硬性要求
- 只做上面两项，不顺手重构 netd 的其他部分。Go 文件的行数豁免只允许减少。
- 由事件驱动：不得轮询、用 `sleep` 等待或计数重试，不得用 `try?` 吞掉决定结局的错误。
- 不修改系统网络配置，不新增依赖，不 commit。

## 验收（写进 `P1-05.progress.md` 的「5f-r（Codex）」一节）
1. **调用点对照**：`git grep -n "publishDaemonStatusChange" mesh/netd` 改前和改后的对照，改后的每一处都要注明属于哪一类入口；列出 `stateTx` 的全部 setter。
2. **删除清单**：`statusObservedPTY`、`LocalPTYCreated`、`noteActivePTYCount`、`lastActivePTYCount`、`ptyStatusMu`，`git grep -w` 的结果为 0。
3. **测试与证据**：强制约束测试、各来源「发布 1 次 / 0 次」测试、基准结果、Swift 合并测试的输出。
4. **全量测试**：
   - `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿；
   - `cd mesh && go vet ./... && go test ./...` 通过；
   - `go test -race ./netd/... ./connsvc/... ./ptyhost/...` 通过。
5. **结果文件**：在 `P1-05.result.md` 的 5f 部分补一行 5f-r。
6. **质询**：任何与本卡不一致的地方先写在这里。
