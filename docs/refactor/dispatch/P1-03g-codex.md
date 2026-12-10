你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3g：收尾**（P1-03 的最后一步）。

产品尚无正式用户：**不兼容旧版本对端或客户端，不保留数据迁移**（用户裁定 2026-12-09）。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.md`（任务第 7 项与 DoD）、`P1-03.progress.md` 的「3g 范围补充」及之后各节
3. `docs/refactor/cards/P1-00-interface.md` §10（Q27–Q38）
4. `docs/refactor/BACKLOG.md` 中阶段为 P1-03 的条目

## 范围

### A. 删除旧版本兼容分支（用户裁定）
- `ptyhost/attach_leg.go`：不带 `clientInstanceId` 的旧单客户端重连。`clientInstanceId` 改为必填，缺失时返回 400 或协议错误。
- `ptyhost/caller.go`：仅靠公钥鉴权、`ownerUserID` 为空的旧会话。
- `connsvc/stream_pty_peer.go`：旧对端为未知 ID 新建会话的处理（约 210 行处）。
- `frame/pty.go`：`WriteControl` 的旧 action 载荷，以及只为它存在的帧解析分支。
- **再全仓搜索**同类分支：注释含 legacy、old peer、旧版、backward、compat 的条件分支，可选字段缺失时的回退等。逐条列出：删除的，以及保留的及其理由。
- 字段由可选改为必填属于契约变更：同步更新 golden、`WIRE.md` 与 P1-00 中相关的描述。本卡获准做这些修改。

### B. 删除一次性数据迁移（用户裁定）
- 整个 `conn/trust_migrate.go`：`known_hosts.json` 指纹导入、`.legacy-pins.json`、`sshmon-<64hex>` 别名迁移，以及 `trust.go` 中 `WithLegacyJSONPath`、`WithLegacyAliasTargets`、`legacyPins` 的接线和检查分支。
- `connsvc/preferences_disk.go` 中从 `net_prefs.json`、`conn_prefs.json` 导入偏好的逻辑。
- `connsvc/service.go` 中的旧 JSON 路径配置，以及对应的迁移测试。
- 注意：`LegacySSHMonAlias` 镜像了 Swift 的 `hostKeyAlias`。如果信任名仍在用它算别名，那就不是迁移而是现行逻辑，这种情况改名并保留，不要删除。

### C. SSE 快照边界（契约 P1-00 §10 Q38）
- 按 Q38 实现快照边界事件与 `epoch`。
- 测试覆盖三种情况：游标过期、netd 重启（epoch 变化）、正常补发（无快照）。断言客户端可依据边界整体替换状态。
- 更新 golden 与 `WIRE.md` 中的 SSE 部分。

### D. 文件拆分（BACKLOG 转给 P1-03）
- `conn/wire.go`（563 行）：按职责拆分，例如 `wire_prompt.go`、`wire_pty.go`。只移动代码，不改语义，golden 不变。
- `sshcore/portforward.go`（1207 行）：按「规则管理、重连等待、状态上报」拆成 ≤500 行的文件。只移动代码、不改行为，并从 allowlist 移除或下调上限。

### E. 端到端脚本 `scripts/e2e/conn-*.sh`（P1-03 任务第 7 项，供 P1-07 使用）
- 场景各一个脚本：`conn-direct.sh`、`conn-jump.sh`、`conn-lan.sh`、`conn-mesh-direct.sh`、`conn-mesh-relay.sh`、`conn-bypass-tun.sh`、`conn-openssh.sh`，加一个公共库 `scripts/e2e/lib/conn.sh`。
- 每个脚本：
  - 通过 netd 控制 socket 走 `/v1/conn/plan → ticket → stream`，执行一条确定的命令（例如 `echo airtty-e2e-<随机>`）并核对输出。
  - 从 SSE 或首个 route 帧取 `RouteInfo` JSON 并打印，断言 `kind`（以及适用时的 `engine`、`via`）符合场景。
  - 最后一行输出 `PASS` 或 `FAIL: <原因>`，退出码与之一致。
  - 目标主机、跳板、对端节点 ID 等通过环境变量传入，并在脚本头部说明。缺少必需变量时输出 `SKIP: <缺什么>`，退出码 77。
- `conn-bypass-tun.sh`：运行前后各记录 `netstat -rn`（Windows 用 `route print`，**只读**）并比较，差异非空即 FAIL。脚本中不得出现任何修改路由、DNS、代理、防火墙的命令；`TestNoOSNetworkMutation` 的扫描范围要覆盖 `scripts/e2e/`。
- 自检：新增 `scripts/e2e/selftest.sh`，用 `internal/testkit` 的本地 SSH 服务器和一个临时 netd 跑通 `conn-direct.sh` 与 `conn-openssh.sh`（本机有 `/usr/bin/ssh` 时），证明脚本本身可用。其余场景需要真实网络，由 P1-07 执行。
- 脚本通过 `shellcheck`（本机有就跑；没有就在结果中说明）。

### F. 交付 `P1-03.result.md`（AGENTS.md 第 7 条）
- `docs/refactor/cards/P1-03.result.md` 汇总 3a–3g：
  - 做了什么、删了什么
  - 契约变更清单（Q27–Q38）
  - 测试命令与输出摘要、证据路径（`phase-1-evidence/`）
  - Swift 侧给 P1-05 的完整迁移清单（合并 3e、3f、3f2 及本步各自列出的调用点，去重后按文件整理）
  - 未完成项
- DoD 自检：在 `mesh/` 下 `git grep -E '"/v1/ssh/(ticket|bridge|prompts)'` 为零。

## 硬性要求
- `connsvc` 不依赖 `netd`/`mobile`；锁序 `Service.mu → lifecycle → eventHub`；非测试文件 ≤500 行，函数 ≤80 行；`go.mod` 不变；不碰 `App/**`、`Packages/**`；不修改系统网络配置；不 commit。
- 不得为通过测试而放宽断言。拿不准的地方停下写进结果。
- 已知偶发失败（属于 Agent Broker 缺陷，不在本卡范围）：`TestM5BrokerBridgeLRUEvictionPreservesActiveSession`、`TestAgentBrokerEventsRingPaginationTruncationAndControlTokenAuth`。

## 自查（写进结果）
1. 全仓还剩哪些兼容旧版本的分支或数据迁移？逐条说明保留理由。
2. 拆分后是否有任何行为变化？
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
CGO_ENABLED=1 go build -buildmode=c-archive -o "$PWD/../.build/cbridge-darwin.a" ./mobile/cbridge
git grep -E '"/v1/ssh/(ticket|bridge|prompts)' -- . ; test $? -eq 1
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh && ./scripts/e2e/selftest.sh
```

## 交付
- 在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3g（Codex）」一节。
- 写 `docs/refactor/cards/P1-03.result.md`。
- race 日志写到 `docs/refactor/phase-1-evidence/p1-03g-race.log`，selftest 输出写到 `p1-03g-e2e-selftest.log`。
