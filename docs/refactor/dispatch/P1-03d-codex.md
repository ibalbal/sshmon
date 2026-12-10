你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3d：OpenSSH 托管 + 原生 ProxyCommand**。

## 先读（按顺序）
1. `AGENTS.md`（规则；本任务你负责 `mesh/**`）
2. `docs/refactor/cards/P1-00-interface.md`：§7 #6、#14；§8 Q10、Q11、Q14、Q16；§10 **Q28、Q29、Q31、Q32**（Q31、Q32 是本步新裁定，与 Q29、架构 T4/T5 冲突处以 Q31、Q32 为准）
3. `docs/refactor/cards/P1-03-arch.md` §4（`connsvc/openssh/*`）、§7 T3–T6
4. `mesh/conn/WIRE.md` §3（帧格式不变，openssh 引擎产出的流与 sshcore 完全一致）
5. `docs/refactor/cards/P1-03.progress.md`：3a–3c 的结果与三轮审查，**特别是「3c 审查」**
6. 现有实现：
   - `mesh/connsvc/*`（重点 `http_stream.go`、`http_plan_ticket.go` 的 `validateStreamPlan`、`stream_exec.go`、`stream_sftp.go`、`stream_monitor*.go`、`stream_pty_hosted.go`、`maintenance.go`）
   - `mesh/conn/planner.go`（`detectOpenSSHFallback`）、`mesh/conn/dialer.go`、`mesh/conn/sshconfig.go`（ssh 可执行文件的解析）、`mesh/conn/trust_*.go`
   - `mesh/conn/bypass/bypass.go` 的 `RunDirectDial`，`mesh/netd/cmd/sshmon-netd/main.go`
   - `mesh/ptyhost`（`LaunchSpec`、`GetOrCreate`）
   - **参考（只读，不改）**：Swift 现有的 OpenSSH 回退 `Packages/SSHMonKit/Sources/SSHMonSSHMac/SSH/SSHArguments.swift`、`SSHAuthenticationBroker.swift`、`SSHLocalIPC.swift`、`SSHOrphanSweeper.swift`、`App/Helpers/SSHMonAskpass/main.swift`。它们是经过实际使用的参考：ssh 参数、提示文本分类、askpass 回复的长度与换行限制、校验服务端 PID 防伪造 socket、孤儿进程清理。能沿用的规则照搬到 Go，并在结果中写明对应关系；不要照搬的要说明原因。

## 目标
1. `Engine=openssh` 的四种流（pty、exec、sftp、monitor）以及运维路由 test、deploy-key 都能工作，替换 3c 在签票时返回 `opensshRequired` 的分支。forwards 仍返回 `opensshUnsupported`（Q11）。
2. Q28：`PlatformCaps.OpenSSH=true` 时，ssh_config 里的 `ProxyCommand` 由 Go 原生执行，不再触发 OpenSSH 回退。

## 设计要求（审查会逐条核对。功能做完但设计不合格，同样不通过）

### A. 只留一份实现，引擎差异压在最底层
- exec、sftp、monitor 的帧泵、输出上限、超时与写入预算（3c 审查新增的 `execExitWriteBudget`）、SM2 行扫描、detail/basic 切换**对两种引擎只能有一份**。先抽出与引擎无关的「远端进程」抽象（stdin / stdout / stderr / 等待退出码 / 关闭），sshcore 的 `ssh.Session` 与 OpenSSH 的 `exec.Cmd` 各实现一次，现有流代码改为依赖该抽象。不允许出现 `streamOpenSSHExec` 这类复制出来的第二套泵。
- openssh 的 PTY 走 `ptyhost`：复用 `stream_pty_hosted.go`，只把「本机 shell」换成「ssh 进程」的 `LaunchSpec`。会话 ID、续连偏移、close/detach 语义与 local 引擎相同（托管 PTY 有真正的 `ptySessionId`，可分离续连）。
- 退出码与错误：ssh 以 255 退出表示 ssh 自身失败。在 `LC_ALL=C` 下按 stderr 文本归类为契约错误码（authFailed、hostKeyChanged、unreachable、timedOut…）。归类函数只写一个，exec、sftp、monitor、test、deploy-key 共用；归类不了的报 `internal`，消息保留原文（经 `SanitizeErrorMessage`）。

### B. 辅助进程统一回连（Q31）
- askpass 与 ProxyCommand 都是 netd 可执行文件本身。`main.go` 启动时，若存在 `AIRTTY_HELPER_TOKEN`，并且进程以 askpass 方式被调起（`SSH_ASKPASS` 指向自身、参数为提示文本），就进入 askpass 模式；`direct-dial` 子命令在有该令牌时走 `internal/dial`。客户端代码放在 `connsvc/openssh`，`main.go` 只做分派。
- 令牌：每个 openssh 会话一个，作为该会话的状态记在 `Service` 的会话表里，会话移除时作废。内部路由在 connsvc 中注册，用常数时间比较校验令牌。netd 的 `controlTokenMiddleware` 只对 `/v1/conn/internal/` 改为交给 connsvc 校验；其余路由行为不变。控制令牌**不得**进入 ssh 子进程环境。
- `POST /v1/conn/internal/askpass`：把提示交给 `PromptBroker.Ask`，提示归属该会话（SSE prompt 事件带该 sessionId；`interactive=false` 的会话直接以 authRequired / hostKeyUnknown 失败）。分类：密码、口令短语、主机指纹确认（`SSH_ASKPASS_PROMPT=confirm`）、FIDO2 触碰通知（`SSH_ASKPASS_PROMPT=none`，只展示、不等回答）；其余按 `challenge` 原文透传，不猜测。回复写 stdout 时沿用 Swift 版的长度与换行限制；取消或超时时以非零码退出。
- `GET /v1/conn/internal/dial`：101 升级后为裸字节。netd 用该会话路由计划的首选步骤，经与 sshcore **同一个** `conn.Dialer` 拨出（含 Mesh、TUN 绕过、下面 C 节的原生 ProxyCommand），把实际路由（`BypassTUN`、`Interface`、`Via`）发布为该会话的 route 事件，然后双向转发。`direct-dial` 这一侧只负责把 stdin/stdout 接到这条连接，遵循现有 netcat 语义：stdin EOF 只半关闭写端，读完对端数据再退出。
- 现有不带令牌的 `direct-dial --target` 独立模式仍被 Swift 旧路径使用，本步保留但不扩展；在 BACKLOG 登记「随 P1-05 删除 Swift OpenSSH 路径后在 3f 删除」。

### C. 原生 ProxyCommand（Q28）
- 由 `conn` 的 Dialer 实现。它是「拨出第一跳」的一种方式，sshcore 与上面的 `internal/dial` 因此自动共用。不要在 sshcore 里另写一份。
- 启动方式与 OpenSSH 一致：`$SHELL -c "exec <展开后的命令>"`，`%h %p %r %n %%` 按 OpenSSH 规则展开。用 `os.Pipe` 构造支持 deadline 的 `net.Conn`；`Close` 结束子进程（进程组），不留僵尸。子进程 stderr 有界收集，拨号失败时放进错误消息（脱敏）。
- 路由：`Kind=direct`，`Via` 为空，`RTTms` 取握手实测，`BypassTUN=false`（子进程的网络不受我们控制）。
- 规划结果怎样携带 ProxyCommand 由你设计，但**不得改变任何 golden 或 JSON 线路格式**：内部字段用 `json:"-"`，或在拨号时按 Target 重新解析，二选一并说明理由。
- Planner：`Caps.OpenSSH=true` 时删除 ProxyCommand 触发；`false` 时保持 `opensshUnsupported`。同一主机同时配了 ProxyJump 与 ProxyCommand 时，按 OpenSSH 的实际行为处理，并写测试固定下来。

### D. ssh 参数与 ControlMaster（Q11、Q32、架构 T4）
- `connsvc/openssh/argv.go` 是组装 ssh 参数的唯一位置。参数包括：`ControlMaster=auto`、`ControlPersist=600`、`ControlPath=<短目录>/%C`、`UserKnownHostsFile`、`StrictHostKeyChecking=ask`、`ProxyCommand=<netd> direct-dial %h %p`、端口、用户、身份文件、`-tt`（仅 PTY）、`-s sftp`（仅 SFTP）。用户名和主机以 `--` 分隔，或用 `-l` / `-p` 传递，杜绝参数注入（例如以 `-` 开头的主机名）。
- ssh 可执行文件与 `conn.NewOpenSSHConfigResolver` 用同一个解析结果，不另写查找逻辑。
- `ControlPath` 目录：macOS 的 Unix socket 路径上限是 104 字节。按顺序挑选第一个「展开 `%C`（40 位十六进制）后不超限」的目录，权限 0700，并校验属主是当前用户。
- `UserKnownHostsFile` 先写 App 的 known_hosts，再写 `~/.ssh/known_hosts`。用测试确认 OpenSSH 的实际行为是否满足 Q14「app 优先」；不满足时写进结果，不要自行改契约。ssh 接受新指纹后会直接写 App 的 known_hosts，确认 `FileTrustStore` 之后的读取能看到它（只有一份数据，不另建缓存同步）。
- master 退出（Q32）：`servers/{id}/evict` 与 `Service.Close` 对相应 master 执行 `ssh -O exit`（有超时）；`sessions/{id}/close` 不执行。netd 异常退出后残留的 master，参照 Swift 的 `SSHOrphanSweeper` 在 Service 启动时清理本服务目录下的 socket。

### E. 生命周期
- openssh 引擎 `Probe=nil`，route 的 `RTTms=-1`（Q16），不做流内重连：ssh 进程退出就结束流，SSE 报 `closed`（带 exitCode）；255 并已归类为错误时先报 `failed`。
- 所有子进程（ssh、ProxyCommand）在会话关闭、流结束、`Service.Close` 时都必须回收。用测试断言没有遗留进程。
- 3c 的硬性要求继续有效：锁序 `Service.mu → lifecycle → eventHub`；持锁时不启动进程、不读写管道、不拨号；新机制取代旧机制时同一步删掉旧的。

## 交付前自查（写进结果，逐条回答）
1. 有没有两份做同一件事的代码？列出你合并掉的重复。
2. 哪些地方是「打补丁」式的特例分支（例如 `if engine == openssh` 散落在多个流里）？应当一处都没有，或说明为什么必须保留。
3. 对 A–E 每一节：有没有比本派工更简单或更统一的做法？有就采用，并在结果中说明；需要改契约的，写进结果，由 Claude 裁定。
4. 新增的每个锁、goroutine、子进程：由谁持有，何时结束。

## 测试
- 单元：参数组装（含注入防护、ControlPath 长度回退）、`%` 展开、stderr 错误归类、askpass 提示分类、令牌作废后内部路由拒绝访问。
- 集成（macOS，需要本机 ssh）：用 sshcore 已有的测试 SSH 服务器作为 sshd，Planner 注入 openssh 触发条件（例如 GSSAPI），跑通 pty（session → route → 输出、detach 后续连、close）、exec、sftp 读写、monitor、test、deploy-key；askpass 走密码与主机指纹确认两条路径；ControlMaster 复用（第二个 exec 不再询问）与 evict 后 master 退出；原生 ProxyCommand 用 `nc` 或测试内的小程序接通 sshcore，并跑一次 `internal/dial`。本机没有 ssh 时用 `t.Skip` 并写明原因，不要假装通过。
- 回归：3c 全部测试不改断言（迁移到新抽象的测试除外，在结果中说明）。

## 规则
- 非测试文件 ≤500 行，函数 ≤80 行，`./scripts/check-go-file-size.sh` 通过；存量文件变短时按提示降低 allowlist。
- go.mod 不变，不引入新依赖。需要新库、新协议或新 IPC 时停下，写进结果。
- 不改 golden、`conn/wire.go`、`WIRE.md`；契约问题写进结果。
- 不碰 `App/**`、`Packages/**`；绝不修改系统网络配置（ProxyCommand 由用户配置并以用户身份运行，我们只启动它，不改路由、DNS、代理、防火墙）；不上传；不 commit、不 push、不建分支。
- 范围外问题写进 `docs/refactor/BACKLOG.md`。

## 环境（在 `mesh/` 下）
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
```
绑定本机端口或启动 ssh 的测试在沙箱内会被拒绝，按需申请提权。

## 验收（全部通过，输出摘要写进结果）
```sh
cd mesh
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore     # 无输出
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame && GOOS=linux go vet ./connsvc/... ./netd
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go vet ./connsvc/... ./conn/...   # iOS 编译不受 OpenSSH 代码影响；跑不起来就写明原因
go test -race -count=1 ./conn/... ./connsvc/... ./frame/... ./sshcore/... ./ptyhost/... ./netd/... ./mobile/...
go test -race -count=5 ./connsvc/...
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```
已知且与本任务无关：`GOOS=windows go vet ./mobile` 失败；`server/relay.go`、`server/udp_relay.go` 未经 gofmt；`TestCrossAccountGrantTicketAndInstantRevocation` 偶发失败（见 BACKLOG）。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3d（Codex）」一节：新增和修改的文件（行数与职责）；与 Swift 参考实现的对应关系；删除的旧符号；「交付前自查」四问的回答；锁、goroutine、子进程的归属；测试命令与输出摘要；留给 3e 的事项；未完成项。race 日志写到 `docs/refactor/phase-1-evidence/p1-03d-race.log`。
