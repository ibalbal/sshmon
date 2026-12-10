你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3f2 返工**。你在 3f2 末尾报告了两处缺口，本次修复。契约已由 Claude 写入 P1-00 §10 **Q35**，先读它。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.progress.md` 末尾的「3f2（Codex）」
3. `docs/refactor/cards/P1-00-interface.md` §8 Q1、§10 Q35
4. `mesh/connsvc/stream_monitor_peer.go`、`stream_pty_peer*.go`、`http_plan_ticket.go`、`conn/planner.go`、`netd/connsvc_hooks.go`、`netd/inbound_streams.go`、`netd/sftp.go`

## R1：撤权必须终止流（Q35「拒绝不重试」）

**根因**：
- `openPeerMonitor` 在 `OpenPeerStream` 出错或 `!response.OK` 时一律返回 `conn.ErrRouteUnavailable`，这是可重试错误。
- 中途撤权导致流断开后，又走 `st.reconnect`。
- 结果是撤权后连接一直停在 reconnecting，HTTP 流不结束。

3f2 把 E2E 断言从「3 秒内 EOF」放宽成了「指标停止」。这是用改测试来掩盖缺陷，**不允许**。

要求：
- 在 netd 的 hook 边界（`ConnServiceHooks` 里的 `OpenPeerStream` 及其流的读写错误）统一分类，并且**只写在这一处**：
  - 对端拒绝：QUIC 应用错误 `0x1401`，或 `StreamOpenResponse` 为 `!OK` 且属于授权拒绝。映射为 `conn.APIError{Code: policyDenied, Retryable:false, Stage: route}`。
  - 暂时不可达：映射为可重试的 `routeUnavailable`。
  - 如果靠 `Error` 字符串无法可靠地区分拒绝，就在 netd 内部用类型化错误，或者用已有的 QUIC 错误码区分，**不要匹配字符串**。必要时在 `StreamOpenResponse` 增加结构化字段，但它是 wire 契约，修改前先停下报告。
- connsvc 的 PTY、monitor、SFTP 对端流删除各自的「失败一律 routeUnavailable」，直接透传 hook 返回的 `APIError`。`st.reconnect` 遇到不可重试错误时，会话转为 `failed(policyDenied)` 并结束流。确认这条路径对所有对端流都成立。
- **恢复**原 E2E 的严格断言：撤权后 3 秒内 HTTP 流到达 EOF，SSE 依次出现 `failed(policyDenied)` 与 `closed`。再为 PTY 加一个同样的撤权测试。
- 从 BACKLOG 删除「共享撤权后的连接状态」条目，或标为已完成。

## R2：对端原生 SFTP（Q35）
- Planner：`kind=sftp` 且目标为 `PeerService=peer`（或对端声明 PEER_SFTP 能力的 Mesh 目标，按 Q35 和现有 PEER_METRICS 分流的同一规则）时，规划为 `Engine=netd`；否则照旧。
- `validateStreamPlan` 允许 `netd + sftp`。
- connsvc 新增对端 SFTP 流，经 `OpenPeerStream(StreamPeerSFTP)` 打开，101 后双向转发裸字节，处理半关闭。复用 exec/SFTP 现有的泵和收尾，不要再写一套。是否支持热迁移、续连，与旧 `/v1/bridge/sftp` 的语义保持一致，并说明依据。
- 恢复 3f2 删掉的覆盖：通过新票据完成端到端 SFTP（权限、二进制、文件操作、半关闭），共享策略不允许时返回 `policyDenied`。
- 同步 `mesh/CONTRACT.md` §3.3：删除旧 CLI 说明，改为指向 `/v1/conn/stream/sftp`。
- 从 BACKLOG 删除「原生对端 SFTP」条目，或标为已完成。

## 硬性要求
- `connsvc` 不依赖 `netd`/`mobile`；锁序不变。
- 非测试文件 ≤500 行，函数 ≤80 行；`go.mod` 不变；不改 golden、`conn/wire.go`、`WIRE.md`；不碰 `App/**`、`Packages/**`；不修改系统网络配置；不 commit。
- **不得为通过测试而放宽断言。** 测试不过，说明是实现有问题。
- 拿不准的地方停下写进结果，不要自行决定。

## 自查（写进结果）
1. 「对端拒绝 → policyDenied」的分类是否只有一处？列出位置。
2. connsvc 中是否还有把开流失败一律映射为 `routeUnavailable` 的地方？
3. 有没有更好的做法？

## 验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore proto cmd
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame ./sshcore && GOOS=linux go vet ./connsvc/... ./netd ./sshcore
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/... ./mobile
go test -race -count=1 ./...
go test -race -count=3 ./connsvc/... ./netd/... && go test -race -count=3 . -run '^TestFullSystemServerAndMultiPeerE2E$'
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3f2 返工（Codex）」一节，写明：
- R1、R2 各自的改法
- 删除的符号
- 自查三问的回答
- 测试输出摘要

race 日志写到 `docs/refactor/phase-1-evidence/p1-03f2-r-race.log`。
