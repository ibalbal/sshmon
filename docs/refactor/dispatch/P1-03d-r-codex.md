你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3d 返工**。3d 的功能已完成并通过验收，但审查认定其中几处是打补丁式的设计，本次只改这些地方。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.progress.md` 末尾的 **「3d 审查（Claude）」**：R1–R5 是本次全部范围，「接受」一节的内容不要改动
3. `docs/refactor/cards/P1-00-interface.md` §8 Q14、§10 Q28、Q29、Q31、Q32
4. 你在 3d 写的代码：`mesh/connsvc/openssh_runtime.go`、`http_internal.go`、`sessions.go`、`tickets.go`、`http_stream.go`、`stream_pty_hosted.go`、`stream_pty_openssh.go`、`remote_process*.go`、`maintenance.go`，`mesh/connsvc/openssh/*`，`mesh/netd/connsvc_hooks.go`

## 范围

### R1：辅助令牌改为进程级授权
- 新建 `helperGrant`：令牌摘要、target、plan、kind、当前提示归属的 sessionId、ctx/cancel。Service 用 `map[[32]byte]*helperGrant`（键为令牌的 SHA-256）保存。`authenticateHelper` 改为计算摘要后查表，不再遍历会话。
- 授权的生命周期跟随 **ssh 进程**：前台进程（exec/SFTP/monitor/运维）在进程回收时作废；托管 PTY 在 ptyhost 会话结束时作废。不再依附连接会话。
- 连接会话对 local 与 openssh 两种托管 PTY 语义一致：流结束（含 detach）即移除会话，SSE 发 `closed`。续连时把授权的提示归属改绑到新会话；没有任何会话绑定时，askpass 请求按 `interactive=false` 处理。
- 删除：`keepsHostedOpenSSH`；`finish`、`closeSession`、`removeSessionLocked`、`issueTicket` 中的 OpenSSH 分支（含跳过 `prompts.CancelSession` 的例外）；`session.openSSH` 字段（若 R1、R2 之后不再需要）。
- `stream_pty_hosted.go` 不再对 `AttachmentMetadata()` 做 `(*hostedOpenSSH)` 类型断言分支：定义一个小接口（例如 `route(ctx)`、`exitError(code)`），local 与 openssh 各实现一次，托管 PTY 代码只依赖该接口。

### R2：master 协调收进 `openssh.MasterManager`
- 新增 `Acquire(ctx, key) (*Master, func())` 或同等 API。`Master` 自己持有锁、路由、就绪信号、认证状态和首次启动串行化。socket 存在性的检测（轮询）只在这里出现一次，并写注释说明为什么只能轮询。
- 从 `Service` 删除 `sshRoutes`、`sshStarts`、`awaitOpenSSHStartupSlot`、`releaseOpenSSHStartupSlot`、`masterSocketExists`、`waitOpenSSHMaster`，以及 `openSSHSession` 中对应字段。`internal/dial` 通过授权找到 master，并把实际路由交给它。
- `relaySFTP` 的 2 s 收尾与 `processOutput` 的 50 ms 排空保留，但要在 openssh 包内用注释说明它们来自 ControlMaster 持有 mux 客户端 stdio 副本这一机制。

### R3：ControlPath 不再使用 `%C`
- 由 Go 计算确定性的 40 位十六进制文件名。键至少包含：serverId（或无 serverId 时的目标身份）、目标主机/端口/用户、跳板链（含每跳身份）、认证方式、身份文件、证书、agent。凭据本身只取摘要。
- 参数里写成 `ControlPath=<目录>/<名字>`；`controlSocketPath` 中对 OpenSSH `%C` 的复刻全部删除。
- 测试：两个只有身份文件不同的目标得到不同的 master；同一目标重复启动复用同一 master。

### R4：Q14「App 优先」由 Go 在启动前保证
- 启动 ssh 前，用信任库按该连接的信任名（与 `HostKeyAlias` 一致）查询 App 文件：已有条目时 `UserKnownHostsFile` 只给 App 文件；否则给「App 文件 + `~/.ssh/known_hosts`」。跳板每一跳各自判断。
- 把 3d 里固定「OpenSSH 接受用户文件匹配」的测试改为断言新行为：App 文件有冲突条目时以 `hostKeyChanged` 失败。

### R5：内部路由精确放行
- `netd/connsvc_hooks.go` 的中间件只对 `openssh.InternalAskpassPath` 与 `openssh.InternalDialPath` 两个精确路径跳过控制令牌，其余 `/v1/conn/internal/*` 仍要求控制令牌。补测试。

## 硬性要求
- 只做 R1–R5。范围外问题写进 `docs/refactor/BACKLOG.md`。
- 新机制取代旧机制时同一步删掉旧的；结果中列出删除的符号。
- 锁序 `Service.mu → lifecycle → eventHub`。`Master` 的锁不得在持有 `Service.mu` 时获取；如必须，写明顺序并保持全局一致。持锁时不启动进程、不读写管道、不拨号、不轮询。
- 非测试文件 ≤500 行，函数 ≤80 行；go.mod 不变；不改 golden、`conn/wire.go`、`WIRE.md`；不碰 `App/**`、`Packages/**`；不修改系统网络配置；不 commit。
- 3d 已有测试的断言保持不变，R4 明确要求修改的那个测试除外。

## 交付前自查（写进结果）
1. 搜索 `openSSH != nil`、`*hostedOpenSSH`、`EngineOpenSSH` 在 connsvc 中还剩哪些出现位置，逐个说明为什么必须保留（预期只剩引擎分派与签票处）。
2. Service 里还剩哪些只为 OpenSSH 存在的字段？
3. 有没有比 R1–R5 更简单的做法？有就采用并说明。

## 环境与验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame && GOOS=linux go vet ./connsvc/... ./netd
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/...
go test -race -count=1 ./conn/... ./connsvc/... ./frame/... ./sshcore/... ./ptyhost/... ./netd/... ./mobile/...
go test -race -count=5 ./connsvc/...
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```
绑定端口或启动 ssh 的测试按需申请提权。已知偶发失败：`TestCrossAccountGrantTicketAndInstantRevocation`、`TestM5BrokerBridgeLRUEvictionPreservesActiveSession`（见 BACKLOG），与本任务无关。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3d 返工（Codex）」一节：R1–R5 各自的改法、删除的符号、自查三问的回答、锁与生命周期说明、测试命令与输出摘要。race 日志写到 `docs/refactor/phase-1-evidence/p1-03d-r-race.log`。
