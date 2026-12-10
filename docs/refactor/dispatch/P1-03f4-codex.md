你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3f4：修复「有效授权被误拒」的竞争**。

## 为什么必须修
Q35 规定拒绝不重试：对端一旦以「未授权」拒绝，会话立即进入 `failed(policyDenied)` 并结束。以前误拒会被当作「暂时不可达」自动重试，用户感觉不到；现在它会直接变成用户看到的「对方已停止共享」，并断开会话。

所以「有效授权被误拒」必须为零，不能靠重试掩盖。

## 证据
BACKLOG 条目 `TestCrossAccountGrantTicketAndInstantRevocation`（`mesh/netd/netd_test.go`）：
- 全量 `-race` 中偶发：持有有效 GrantTicket 打开 PEER_METRICS 流，被对端以未授权拒绝（3f3 之前是 `0x1401 unauthorized caller`，3f3 之后应带具体原因）。
- 单独运行通常通过。
- 日志见 `docs/refactor/phase-1-evidence/p1-03b-review2-race.log`、`p1-03f2-race.log`。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.progress.md` 末尾的「3f3（Codex）」
3. `docs/refactor/BACKLOG.md` 中该测试的条目
4. `mesh/netd/inbound_streams.go`（`authorizeInboundStream`）、授权票据的签发、刷新、缓存与撤销表（`revocations.json`）相关代码，以及服务端下发授权的路径

## 要求
1. **先定位根因，再动手。** 用 `-race -count=N`、`-run` 加压，必要时加临时诊断日志（交付前删除），复现并说清楚：
   - 是哪两个事件之间的竞争（例如票据刚签发而对端缓存还没刷新、撤销表加载与验证并发、时钟偏差、持锁顺序……）
   - 为什么全量运行更容易触发
2. **从结构上修复**：让「授权有效」的判定在对端是确定的、原子的。可选思路，由你按根因选择，并说明理由：
   - 验证所需的数据随请求携带并可独立验证（票据自包含签名与有效期），不依赖异步刷新的缓存
   - 缓存未命中时同步拉取或验证，而不是直接拒绝
   - 撤销表的加载、更新与验证在同一把锁或同一快照下进行

   **不允许**：在拒绝前 sleep 或重试、放宽测试、把拒绝改成可重试。
3. 若根因牵涉服务端（`mesh/server`）或票据协议，按「拿不准就停下」处理：写清根因与可选方案，不要自行修改契约。
4. 测试：
   - 该测试单独 `-race -count=50` 全部通过
   - 全量 `-race` 连续 3 轮无此失败
   - 新增一个确定性测试，用钩子或可控时钟把竞争窗口固定下来，修复前失败、修复后通过
   - 结果中写明修复前的失败率与修复后的结果
5. 3f3 新增了「在线目标首次遇到未同步的有效授权时，后台拉取授权列表」。它与本竞争直接相关：确认有效授权在列表同步完成前不会被拒绝。
6. BACKLOG 中该条目标为已完成，并写明根因一句话。顺带检查 `TestM5BrokerBridgeLRUEvictionPreservesActiveSession` 与 Agent Broker 分页偶发失败（3f3 记入 BACKLOG）是否同源。不同源则不动，只在结果中说明。

## 硬性要求
- `connsvc` 不依赖 `netd`/`mobile`；锁序不变（若改授权相关锁，写清新的顺序）；文件 ≤500 行，函数 ≤80 行；`go.mod` 不变；不碰 `App/**`、`Packages/**`；不修改系统网络配置；不 commit。

## 验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
go vet ./...
go test -race -count=50 ./netd -run '^TestCrossAccountGrantTicketAndInstantRevocation$'
for i in 1 2 3; do go test -race -count=1 ./... || break; done
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3f4（Codex）」一节，写明：
- 根因（时序图或事件序列）
- 修法与理由
- 确定性测试
- 修复前后的数据
- 测试输出摘要

race 日志写到 `docs/refactor/phase-1-evidence/p1-03f4-race.log`。
