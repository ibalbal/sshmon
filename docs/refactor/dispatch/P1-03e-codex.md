你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3e：iOS/MAS 进程内连接服务 + cbridge `SMConn_Connect`**。

这是重构：**不保留、不迁就旧的 mobile SSH 代码**。目标架构确定后，直接删掉旧实现。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.md`、`P1-03-arch.md`（T2、「mobile 侧收尾」），`P1-03.progress.md`（3d 与 3d 返工复审是现状）
3. `docs/refactor/cards/P1-00-interface.md` §8 Q14、Q15，§10 Q27、Q28，以及本卡新增的 Q33
4. 现有代码：
   - `mesh/mobile/cbridge/main.go`
   - `mesh/mobile/*.go`
   - `mesh/netd/connsvc_hooks.go`、`mesh/netd/daemon.go`（`SandboxInProcess`）
   - `mesh/connsvc/service.go`
   - `mesh/ptyhost`

## 目标架构

```
Swift（iOS / MAS）
  └─ SMConn_Connect() -> fd ──HTTP/SSE/101──┐
                                            ▼
mesh/mobile.Runtime（进程级，唯一）
  ├─ connsvc.Service（唯一的 SSH 运行时：连接池、提示代理、信任库、会话管理）
  ├─ http.Server（常驻，处理器 = Service.Handler()）
  ├─ ptyhost.Host（仅 MAS；iOS 为 nil）
  └─ Mesh 引擎：进程内 netd.Daemon（可随登录重启，注入同一个 Service）
```

- 与 macOS 的唯一差别是 Swift 拿 socket 的方式。语义、错误码、SSE、流字节格式全部来自同一份 `connsvc` 代码。
- `cbridge` 最终只导出：`SMMobile_Init`、`SMMobile_MeshCall`（仅 Mesh 账户、节点、分享、转发控制面）、`SMMobile_FreeString`、`SMConn_Connect`。

## 范围

### A. 删除旧 mobile SSH 运行时
**所有** SSH 能力改由 `connsvc` 提供，以下内容整块删除：
- `BridgeManager` 中的 SSH 部分：`pool`、`forwards`、`broker`、`pollAdapter`、`lifecycle`、`memTrust`、`customTrustStores`、`knownHostsPaths`、`collectors`、`terminals`，以及它们的方法：
  - 终端：`OpenTerminal`／`Read`／`Write`／`Resize`／`Close`／`DetachTerminal`、`runTerminal`
  - 采集器：`StartCollector`／`Poll`／`SetCollectorDetail`／`Stop`、`runCollector`
  - 执行与提示：`ExecScript`、`RespondPrompt`、`watchHostKeyPrompts`
  - 规划与信任：`planSSHRequest`、`sshDialOptions`、`planner`、`trustStoreForPath` 等
- `MeshCall` 中的 SSH 方法：`generateSSHKey`、`pollSSHPrompts`、`respondSSHPrompt`、`testSSH`、`deploySSHKey`、`measureSSHRTT`、`disconnectSSH`、`resetKnownHost`、`listKnownHosts`、`detachTerminal`、`probeSSHCWD`、`discoverSSHAgents`、`syncPortForwards`、`listPortForwards`。它们在 `/v1/conn/*` 都有对应路由（keygen、prompts、test、deploy-key、sessions/close、trust、cwd、agents、forwards/sync、forwards/status，流 detach）。如发现某个确实没有对应，停下并写进结果，不要自己加路由（契约由 Claude 改）。
- 只为上述功能存在的文件或函数：`ssh_client.go`、`terminal.go`、`sftp_*.go`，以及 `mesh_client.go` 中的 `OpenPeerPTY*`、`inProcessPeerPTYCoordinator`、`StreamPeerMetrics`、`OpenPeerSFTP` 等。规则：从保留的四个导出和测试出发，不可达的代码一律删除。
- `cbridge/main.go` 中除上述四个导出以外的全部导出。
- `MeshMobileEngine` 自己打开的 `stateDir/known_hosts` 信任库，改用 Service 的。
- mobile 中对 `netd.LegacyPromptPoller` 的使用。netd 自身的使用仍归 3f。
- 被删代码的测试一并删除。仍有价值的行为测试改写为走 `SMConn_Connect` 的版本，见「测试」。

删除后 `mesh/mobile/manager.go`、`mesh_client.go` 应大幅缩短：从 allowlist 移除，或下调到新行数。

### B. `mobile.Runtime`：进程级唯一的 Service
- 新类型（名字可定），在 `SMMobile_Init(stateDir)` 时创建。生命周期与进程相同，**不随 daemon 重启**。`stateDir` 变化时整体关闭后重建。
- 进程内 daemon 不得再建第二个 Service。给 `netd.Config` 加注入项（例如 `ConnService *connsvc.Service`）：设置时 `NativeSSH()` 包装注入的 Service，不再自己 `connsvc.New`，`Daemon.Close` 也不关闭它。mobile 每次启动或重启 daemon 都注入同一个 Service。

### C. Hooks 映射只写一份
- 把 `netd/connsvc_hooks.go` 的 `connectionServiceHooks` 改为导出函数，例如 `netd.ConnServiceHooks(resolve func() (*Daemon, error), base connsvc.Hooks) connsvc.Hooks`：
  - 每个与 daemon 相关的钩子在调用时取**当前** daemon。
  - 取不到时，对端钩子返回现有的「Mesh 未连接」错误，`PeerLookup` 返回 `false`。
  - netd 自己调用时传入恒返回自身的 `resolve`。
  - mobile 传入处理休眠唤醒的取法（现 `getDaemonForPeer` 的语义）。
- 平台差异只放在 `base` 里：
  - iOS：`Caps{OpenSSH:false, BypassTUN:false}`、`SSHConfig=nil`、`PTYHost=nil`
  - MAS：`Caps{OpenSSH:false, BypassTUN:true}`、`SSHConfig=nil`、`PTYHost`＝进程内 `ptyhost.Host`（见 D）
  - 两者 `ControlSocket=""`、`Executable=""`
- `Preferences`：没有 daemon 时返回默认值。`UpdatePreferences` 通过 `EnsureDaemon` 写入，现有偏好文件仍是唯一存储。

### D. MAS 本机终端：进程内 `ptyhost`（契约 P1-00 §10 Q33，Claude 已写入）
- MAS（`GOOS=darwin` 的 cbridge 构建）在 Runtime 中创建一个 `ptyhost.Host`，以 `ptyhost.Caller{Local:true}` 打开本机 PTY。会话随 App 进程结束；detach／resume 在进程内有效。
- iOS 没有本机 PTY：`local` 目标返回 `policyDenied`。
- 如果 `ptyhost` 在 App Sandbox 下有需要处理的限制（例如登录 shell 的选择、环境变量、`setsid`），在 ptyhost 内用平台条件处理，并在结果中说明。不得在 mobile 里再写一套 PTY。

### E. `SMConn_Connect`
- Runtime 方法 `Connect() (int, error)`：
  - 用 `syscall.Socketpair(AF_UNIX, SOCK_STREAM)`，两端设 `CLOEXEC`；darwin 上给 Swift 那端设 `SO_NOSIGPIPE`。
  - Go 端经 `net.FileConn` 转为 `net.Conn` 后关闭 `os.File` 的副本，投递给常驻 `http.Server` 的 channel 监听器。
  - 处理器就是 `Service.Handler()`。fd 只交给本进程，不需要控制令牌。
  - 超时设置与 netd 控制 socket 一致，不得设置会切断 SSE 或升级流的 `WriteTimeout`。
- `cbridge` 导出 `int32_t SMConn_Connect(void)`：未 Init 或已关闭时返回 `-1` 并记录日志。
- `MeshCall` 的 `meshControl` 透传拒绝 `/v1/conn/` 与 `/v1/ssh/`，错误信息提示改用 `SMConn_Connect`。

### 对 Swift 的影响（已知并接受）
本卡删除了 iOS/MAS App 现在调用的旧导出，所以 3e 完成后 iOS/MAS App 在 P1-05 迁移前**无法链接**。不要改 `App/**`、`Packages/**` 去修复它。在结果中列出 Swift 侧失效的调用点（`grep SMMobile_`），作为 P1-05 的输入。

## 硬性要求
- 依赖方向：`connsvc` 不依赖 `netd`/`mobile`；`netd` 可依赖 `connsvc`；`mobile` 可依赖两者。
- 锁序 `Service.mu → lifecycle → eventHub`。Runtime／engine 的锁不得在调用 Service 或 daemon 时持有；持锁时不做 IO、不启动或重启 daemon。
- 非测试文件 ≤500 行，函数 ≤80 行；`go.mod` 不变；不改 golden、`conn/wire.go`、`WIRE.md`；不修改系统网络配置；不 commit。
- 提交分组（由 Claude 之后提交，你在结果中按此分组列文件）：
  1. 接口：`ConnServiceHooks`、`Config.ConnService`
  2. 实现：Runtime、`Connect`、MAS ptyhost
  3. 删除：旧 mobile SSH 与旧导出

## 测试
- `mobile`：`Connect()` 取 fd，用标准 `http.Client`（`DialContext` 返回该 fd 包装的 conn）完成：
  - plan + ticket + `/v1/conn/events` SSE 收到快照
  - 对测试 SSH 服务器打开 exec 流（101）并读到退出帧
  - 一次主机密钥提示 respond 往返
  - darwin 上本机 PTY 流的打开、写入、读出、detach、resume
- 连续 `Connect` 并关闭 100 次，不泄漏 fd（比较 `/dev/fd` 数量）和 goroutine。
- daemon 登录／登出重启前后：Service 实例相同，已有会话仍在，`NativeSSH()` 返回注入的 Service。
- 进程内 `sshcore.Pool`、`conn.Broker`、`FileTrustStore`、`SessionLifecycle` 各只有一个（用测试断言 engine 与 Service 拿到的是同一实例）。
- `netd`：`ConnServiceHooks` 在 `resolve` 出错时各钩子的行为。netd 现有测试不变。
- `MeshCall` 拒绝 SSH 方法与 `/v1/conn/`、`/v1/ssh/` 透传。

## 交付前自查（写进结果）
1. `mesh/mobile` 里还有没有任何 SSH、终端、SFTP、采集器代码？有的话逐个说明。
2. netd 与 mobile 的 hooks 映射是否只剩一份？
3. 有没有比上面更简单或更好的做法？有就采用并说明。

## 环境与验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame && GOOS=linux go vet ./connsvc/... ./netd
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/... ./mobile
go test -race -count=1 ./conn/... ./connsvc/... ./frame/... ./sshcore/... ./ptyhost/... ./netd/... ./mobile/...
go test -race -count=5 ./mobile/...
CGO_ENABLED=1 go build -buildmode=c-archive -o "$PWD/../.build/cbridge-darwin.a" ./mobile/cbridge && grep -o "SM[A-Za-z]*_[A-Za-z]*" "$PWD/../.build/cbridge-darwin.h" | sort -u
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
./scripts/xcode/build-mobile-core.sh   # 只验证 Go c-archive 部分；缺 iOS SDK 时说明原因
```
绑定端口、启动 ssh 或打开 PTY 的测试按需申请提权。已知偶发失败：`TestCrossAccountGrantTicketAndInstantRevocation`、`TestM5BrokerBridgeLRUEvictionPreservesActiveSession`（见 BACKLOG）。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3e（Codex）」一节，写明：
- A–E 各自的改法
- 删除的符号与文件
- Swift 侧失效的调用点清单
- 自查三问的回答
- 锁与生命周期说明
- 按提交分组的文件清单
- 测试命令与输出摘要

race 日志写到 `docs/refactor/phase-1-evidence/p1-03e-race.log`。
