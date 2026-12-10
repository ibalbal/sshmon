你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3f2：删除旧的 Mesh 对端数据通道 `/v1/bridge/*`**。

这是重构：**不保留、不迁就旧代码**。3f 漏列了这一块，本步补删。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.progress.md` 末尾的「3f（Codex）」与「3f 审查（Claude）」
3. `docs/refactor/cards/P1-00-interface.md` §8 Q1（`PeerService=peer`）、§10 Q31

## 现状
netd 仍有一套旧的 Mesh 对端数据通道，新架构已全部替代：

| 旧 | 新 |
| --- | --- |
| `/v1/bridge/pty`、`/v1/bridge/metrics`、`/v1/bridge/sftp` | `/v1/conn/stream/{pty,monitor,sftp}`，`PeerService=peer`（connsvc 对端流） |
| `/v1/bridge/tcp`、`/v1/bridge/host-ssh` | sshcore 经 `Hooks.DialPeerSubnet/DialPeerHostSSH` 拨号；OpenSSH 走 3d 托管加 Q31 内部回连 |
| CLI `dial-tcp`、`dial-host-ssh`、`attach-pty`、`attach-sftp`、`stream-metrics --peer` | 无需替代：Swift 在 P1-05 改走 `/v1/conn/*` |

## 范围
- 删除 `netd/control_routes.go` 中五条 `/v1/bridge/*` 路由，以及：
  - `handleBridge{TCP,HostSSH,Metrics,PTY,SFTP}`、`control_peer_pty.go`
  - `dialControlBridge`、`clientBridgeConn`
  - `RunDialTCP`、`RunDialHostSSH`、`RunAttachPTY`、`RunAttachPTYWithSession`、`RunAttachSFTP`、`RunStreamMetrics` 的 `--peer` 部分
  - 只为这些存在的辅助代码与测试
- 删除 `connsvc.BridgeLegacyPeerPTY`，以及只为它存在的代码（`watchPeerPTYUpgrade` 等若无其他调用方）。`connsvc.UpgradeStream` 若删除后只剩 connsvc 内部使用，改为不导出。
- `sshmon-netd` CLI：删除 `dial-tcp`、`dial-host-ssh`、`attach-pty`、`attach-sftp` 子命令。
- **必须保留** `stream-metrics --local`。它不是桥接：`Packages/SSHMonKit/Sources/SSHMonCore/Metrics/DarwinCollectorScript.swift` 在**远端** macOS 主机上调用它读取本机 Mach 指标。只删 `--peer` 路径，`--local` 的行为和输出格式不变，并补一个测试固定它。
- `mesh/cmd/airtty/main.go:1213` 的 `bridgeEndpoints` 只保留新路由。
- 被删代码中仍有价值的行为断言，如果在 connsvc 对端流的测试里还没有对应，就迁过去，并逐条列出。重点检查：
  - 对端 PTY 的热迁移（upgrade）通知
  - 迁移期间已缓冲输入的投递
  - 链路类型（LinkType）回报
  - SFTP 半关闭
- 删除后 `netd/control.go` 变短，下调 allowlist 上限。

## Swift 影响（已知并接受，P1-05 迁移）
不要改 `App/**`、`Packages/**`。在结果中列出 `grep -rn 'v1/bridge\|dial-tcp\|dial-host-ssh\|attach-pty\|attach-sftp\|stream-metrics' App Packages`（排除 `.build`）的命中，并注明哪些属于保留的 `--local`。

## 硬性要求
- `connsvc` 不依赖 `netd`/`mobile`；锁序 `Service.mu → lifecycle → eventHub`。
- 非测试文件 ≤500 行，函数 ≤80 行；`go.mod` 不变；不改 golden、`conn/wire.go`、`WIRE.md`；不修改系统网络配置；不 commit。
- 拿不准的地方停下写进结果，不要自行决定。

## 交付前自查（写进结果）
1. `grep -rn 'v1/bridge\|BridgeLegacy\|dialControlBridge\|RunDialTCP\|RunAttach' mesh` 的结果，预期为零。
2. netd 中 Mesh 对端数据是否只剩一条路径（connsvc 经 hooks）？
3. 有没有更好的做法？

## 验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore proto cmd
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame ./sshcore && GOOS=linux go vet ./connsvc/... ./netd ./sshcore
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/... ./mobile
go test -race -count=1 ./...
go test -race -count=3 ./connsvc/... ./netd/...
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```
已知偶发失败见 BACKLOG。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3f2（Codex）」一节，写明：
- 删除的符号与文件
- 迁移的断言
- Swift 影响清单
- 自查三问的回答
- 测试输出摘要

race 日志写到 `docs/refactor/phase-1-evidence/p1-03f2-race.log`。
