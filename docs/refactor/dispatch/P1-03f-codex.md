你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3f：删除旧实现 + 收尾**。

这是重构：**不保留、不迁就旧代码**。新实现已经就位（3a–3e），本步把旧的全部删掉，并修掉前几步审查时留下的结构问题。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.progress.md`：全文，重点是各步审查中标为「3f」的条目与「3e 审查（Claude）」
3. `docs/refactor/cards/P1-00-interface.md` §8、§10（含 Q31–Q34）
4. `docs/refactor/BACKLOG.md` 中标为 3f 的条目，以及 `TestNoOSNetworkMutation` 条目

## 范围

### A. 删除旧 SSH 路由与适配层
- 删除 netd 的 `/v1/ssh/*` 全部路由，以及：
  - `native_ssh.go`、`native_ssh_bridge.go`、`native_ssh_maintenance.go`
  - `NativeSSHManager`，以及 `netd/connsvc_hooks.go` 里构造它的代码
  - `LegacyPromptPoller`（`legacy_prompt_poller.go`）
  - `DialOptionsForRequest` 与「每个请求按自定义 `KnownHostsPath` 新建信任库」的逻辑
  - `connectionRequestToTarget` 等只为旧请求格式存在的转换
- netd 改为直接持有 `*connsvc.Service`：字段与构造都叫 Service，不再有「manager」包装。Daemon 启动时就创建它，不再懒加载。3e 的注入（`Config.ConnService`）保留。
- connsvc 中只为旧路由存在的兼容接口一并简化。例如 `TestConnection`、`DeployKey`、`SyncForwards` 现在返回 `(结果, 操作失败, 准备失败)` 三元组，改为只服务 `/v1/conn/*` 的自然签名。凡是只剩旧路由调用的导出方法都要删除。
- 删除 `sshmon-netd direct-dial --target` 独立拨号模式（BACKLOG 条目），只保留 Q31 的会话令牌回连。
- 被删代码的测试一并删除。仍有价值的行为断言（安全、竞态、错误码）若在 `connsvc` 中还没有对应测试，就迁过去，不能直接丢掉。在结果中逐条列出迁移了哪些。

### B. 连接偏好的存储归连接服务（契约 P1-00 §10 Q34，Claude 已写入）
现状：`bypassTUN` 存在 netd 的 `NetPreferences`（`net_prefs.json`），`perHost` 也挂在 daemon 上。所以在 iOS/MAS 上，保存一个 SSH 偏好也要先启动 Mesh daemon。

改为：
- `connsvc` 持有偏好存储：`<StateDir>/conn_preferences.json`，权限 0600，原子写入；内容为 `conn.Preferences` 的 `bypassTUN` 与 `perHost`。无 `StateDir` 时只保存在内存中。
- 删除 `Hooks.Preferences`／`Hooks.UpdatePreferences`。`GET/PUT /v1/conn/preferences` 直接读写这个存储，`BypassTUNSupported` 仍由 `Caps` 决定。
- Service 提供只读访问和变更订阅（例如 `Preferences() conn.Preferences`、`OnPreferencesChanged(func(conn.Preferences)) (cancel func())`）。netd 的 Mesh 传输从这里读 `BypassTUN`，并订阅变更（替代现在读 `d.netPrefs.BypassTUN` 的几处）。
- `proto.NetPreferences` 删除 `BypassTUN` 字段，`/v1/net` 偏好路由不再读写它。
- 迁移：首次启动时，若 `conn_preferences.json` 不存在，就从 `net_prefs.json` 的 `bypassTun` 和 daemon 现有的 perHost 存储读出、写入新文件，再从旧文件中移除这两项。只迁移一次，要有测试。
- mobile：删除 3e 中 `Runtime` 里为偏好写的两个回调（`EnsureDaemon` 落盘那条路径）。改偏好不再启动 Mesh。

### C. 前几步留下的收尾
1. **ControlPath 用 HMAC**（3d 返工复审）：`openssh` 计算控制 socket 名时，对凭据摘要改用 HMAC-SHA256，密钥为首次启动时在控制目录写入的 32 字节随机值（0600，原子创建）。路径跨重启稳定，孤儿清理照常。测试：同一密钥下路径稳定；换密钥后路径不同；密钥文件权限正确。
2. **ForwardManager 重连策略必填**（P1-02 复审 R4.1）：`sshcore.NewForwardManager` 必须传入重连策略，没有就 panic 或返回错误（选一种，并说明理由）。删除 `defaultForwardBackoffDurations`、`defaultForwardBackoffDelay` 以及 `BackoffDelay` 为空时的回退。所有调用方都从 `conn.Lifecycle.ForwardReconnectPolicy()` 取策略。
3. **`TestNoOSNetworkMutation` 扫描整个 `mesh/`**（BACKLOG）：确有需要的例外写成显式允许列表，并逐条说明理由。

## Swift 影响（已知并接受）
- `/v1/ssh/*` 删除后，macOS App 里 `Packages/SSHMonKit/Sources/SSHMonSSHMac/NativeSSH/NativeSSHClient.swift` 的调用在运行时会失败。旧 OpenSSH 路径使用的 `direct-dial --target` 也失效。
- `/v1/net` 偏好路由不再包含 `bypassTun`。
- 这些都由 P1-05 迁移。不要改 `App/**`、`Packages/**`。在结果中列出 Swift 侧受影响的调用点（`grep -rn '/v1/ssh\|direct-dial\|bypassTun' App Packages`）。

## 硬性要求
- 依赖方向：`connsvc` 不依赖 `netd`/`mobile`。
- 锁序 `Service.mu → lifecycle → eventHub`。偏好存储的锁要写清楚在锁序中的位置。持锁时不做文件 IO，或者说明为什么必须在锁内写（例如串行化写入），并保证不在 `Service.mu` 内。
- 非测试文件 ≤500 行，函数 ≤80 行。被删文件从 allowlist 移除，变短的文件下调上限（例如 `netd/daemon.go`、`netd/control.go`）。
- `go.mod` 不变；不改 golden、`conn/wire.go`、`WIRE.md`；不修改系统网络配置；不 commit。
- 提交分组（由 Claude 之后提交，你在结果中按此分组列文件）：
  1. 偏好存储：接口 + 实现 + 迁移
  2. 收尾：C1–C3
  3. 删除：A

## 交付前自查（写进结果）
1. 全仓 `grep -rn 'v1/ssh\|NativeSSHManager\|LegacyPromptPoller\|DialOptionsForRequest\|defaultForwardBackoff' mesh` 的结果。预期为零，有剩余就逐条说明。
2. `connsvc` 还剩哪些导出方法只被 netd 或 mobile 的非 HTTP 路径调用？每个都说明为什么必须保留。
3. 有没有比上面更好的做法？有就采用并说明。拿不准的地方停下写进结果，不要自行决定。

## 环境与验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore proto
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame ./sshcore && GOOS=linux go vet ./connsvc/... ./netd ./sshcore
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/... ./mobile
go test -race -count=1 ./...
go test -race -count=5 ./connsvc/... ./mobile/...
CGO_ENABLED=1 go build -buildmode=c-archive -o "$PWD/../.build/cbridge-darwin.a" ./mobile/cbridge
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```
注意这次全量测试是 `./...`。绑定端口、启动 ssh 或打开 PTY 的测试按需申请提权。已知偶发失败：`TestCrossAccountGrantTicketAndInstantRevocation`、`TestM5BrokerBridgeLRUEvictionPreservesActiveSession`（见 BACKLOG）。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3f（Codex）」一节，写明：
- A–C 各自的改法
- 删除的符号与文件
- 迁移过去的测试断言
- Swift 受影响的调用点清单
- 自查三问的回答
- 锁与生命周期说明
- 按提交分组的文件清单
- 测试命令与输出摘要

已完成的 BACKLOG 条目标为完成。race 日志写到 `docs/refactor/phase-1-evidence/p1-03f-race.log`。
