你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5a-r：流的结束原因随流送达（Q41）与 5a 审查返工**。

**执行方说明**：用户于 2026-12-10 把 P1-05 改派给你。本步获准修改 `mesh/**` 与 `Packages/SSHMonKit/**`，以及 `mesh/conn/WIRE.md` 和 golden；不得修改 `App/**`、`Packages/SwiftTerm/**` 和 P1-00 契约文档。
产品尚无正式用户：不兼容旧格式，旧格式直接删除。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 **Q41**（本卡依据），以及 Q36、Q38、Q40
3. `docs/refactor/cards/P1-05.progress.md`：「5a（Codex）」与「5a 审查（Claude）」
4. `mesh/conn/WIRE.md` §3.3–§3.6、§4

## 背景（审查发现的问题）
`Packages/SSHMonKit/Sources/SSHMonCore/Connection/ConnectionEventStore.swift` 的 `terminalState(_:)` 在流 EOF 后去 SSE 里最多等 1 秒找结束原因，被 PTY、exec、SFTP 三处调用（`AirTTYClientPTY.swift`、`AirTTYClientStreamHandles.swift`、`ConnectionClient.swift`）。这是跨通道凑时序的补丁：系统一卡、SSE 正在重连，原因就丢了，而且每次异常结束都要白等。根源在契约（终态有时只发 SSE），Q41 已修正。

## 范围

### A. Go：按 Q41 发终态消息（`mesh/**`）
- **PTY**：除远端退出（`PTYFrameExit`）外，面向 App 的 PTY 流在关流前一律发控制帧 `{"type":"error","error":<APIError>}`。逐一找出所有结束路径，SSHCore、托管 PTY、对端 PTY 都要覆盖：认证失败、SSHCore 重连耗尽、撤权或拒绝（拒绝原因放在 `error.reason` 和 `error.detail`）、服务关闭、内部错误等。
  - 面向 App 的流删除 `type:"denied"`；对端 netd 之间 QUIC 上的 `proto.PTYControlTypeDenied` 属于内部协议，保留，由 connsvc 转换成 `error`。
  - 如果某条路径本来就以 `PTYFrameExit` 结束，不要重复发。
- **exec**：`ExecExitPayload` 改为 `{"exitCode"?:int,"error"?:APIError}`，按 Q41 的三种情况填写；删除原来的字符串 `error`。
- **monitor**：结束前发 `SM2\t{"kind":"error","error":<APIError>}`；正常 `close` 不发。
- **sftp**：保证**先**发布 SSE 终态，**再**关闭 fd。用测试证明顺序：订阅 SSE 后触发失败，在观察到 fd EOF 之前，终态事件必须已经进入 eventHub。
- 终态都用现有的统一错误映射生成（例如 `connPeerStreamError` 等现有分类器），不要另写一套映射。
- 更新 `WIRE.md` 和 golden：新增 PTY `error` 控制帧、exec 结构化错误、monitor `error` 行，删除 PTY `denied` 和 exec 字符串 error 的样例。

### B. Swift：删除补丁（`Packages/SSHMonKit/**`）
- 删除 `ConnectionEventStore.terminalState(_:)` 及其三处调用。
- PTY、exec、monitor 只凭流内的终态消息判断结局；EOF 时没有终态消息就报连接错误。
- PTY 句柄收到 `error` 控制帧后，把错误交给 `waitExit` 和 Q40 队列（队列丢弃）。拒绝原因通过 `AirTTYConnError.reason/detail` 交给 UI。
- SFTP：EOF 后等待事件库出现该会话的终态，**不设固定时限**；SSE 断开时，等它重连并拿到快照。快照里没有该会话就报连接错误。`close()` 发起的结束不等待。
- 同步解码类型（`PTYControlWireTypes`、exec exit、monitor 行），以及契约测试和行为测试。

### C. 5a 审查顺带项
1. `ConnectionEventStore.start()` 断线重连改成有上限的指数退避：0.25 s 起，翻倍，最长 5 s；连接成功后重置。用可注入的时钟或退避策略测试，不在测试里真的等待。
2. `AirTTYClientPTY.end()` 的 250 ms 关闭期限写成命名常量，并注释它的用途（对方不读时防止关闭卡死）。
3. `ConnectionClient.notifyEnvironment` 失败时用现有日志设施记录，不得静默吞掉。
4. `ConnectionEventStore.resetForFake()` 从生产类型中移到测试替身一侧，或改用其他不把测试钩子留在生产类型上的写法。

## 硬性要求
- Go：`connsvc` 不依赖 `netd`/`mobile`；锁序 `Service.mu → lifecycle → eventHub`；非测试文件 ≤500 行，函数 ≤80 行；`go.mod` 不变。
- Swift：文件 ≤500 行；Swift 6 严格并发；不新增依赖。
- 不修改系统网络配置；不 commit；不改 P1-00 契约文档（有疑问写进结果的「质询」）。
- **不得放宽任何断言**；不得用新的「等一会儿再看」替换旧的等待。
- 已知偶发失败（Agent Broker 缺陷，不在本卡）：`TestM5BrokerBridgeLRUEvictionPreservesActiveSession`、`TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth`。

## 自查（写进结果）
1. 列出 Go 侧所有 PTY、exec、monitor 的结束路径，以及每条路径发的终态消息。
2. Swift 中还有没有任何地方通过 SSE 推断流的结局？
3. 有没有更好的做法？

## 验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l .
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame ./sshcore && GOOS=linux go vet ./connsvc/... ./netd ./sshcore
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/... ./mobile
go test -race -count=1 ./...
go test -race -count=3 ./conn/... ./connsvc/... ./ptyhost/... ./frame/...
```
在仓库根目录：
```sh
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
swift build --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit-ios --target SSHMonCore --triple arm64-apple-ios17.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)"
./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh && ./scripts/check-apple-standards.sh && ./scripts/e2e/selftest.sh
git grep -n "terminalState" -- Packages ; test $? -eq 1
```

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5a-r（Codex）」一节。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05a-r-race.log` 和 `p1-05a-r-swift-test.log`。
