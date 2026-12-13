你是 agy（AirTTY 重构的执行代理），执行 **P2-11 返工 2（收尾）**。前两轮改动保留在工作区（未提交）。先读 `docs/refactor/cards/P2-11.review.md` 末尾「返工 1 复审」、`docs/refactor/cards/P2-11.result.md`「返工 1」、契约 `docs/refactor/cards/P2-11-interface.md` A.2、A.6。

**执行方说明**
- 不要 commit；只做下面三项，不扩大范围。
- 允许修改：下列文件，以及 `docs/refactor/cards/P2-11.{progress,result}.md`（result 新增「返工 2」一节）、`docs/refactor/phase-2-evidence/p2-11-r2-*`。不得修改契约。
- 构建目录 `.build/p2-11*`；真实 socket、`./scripts/test-all.sh` 在沙箱外运行；不设夹具环境变量。
- 不得用 sleep 等待、不得用 `try?` 吞掉决定结局的错误。

## 1 · 剩余三处控制 socket 调用方（「不打补丁」：迁移全部调用方）
- **`App/macOS/Settings/General/AutonomyAndQuotaSettingsView.swift` 的 `claudeSetupCommand`（生产缺陷）**：生成给用户的 `claude-quota-hook.sh` 里 `curl` 没带 `AirTTY-Protocol`，现在会被 412 拒绝且被 `|| true` 吞掉，配额上报静默失效。加上 `-H 'AirTTY-Protocol: <版本>'`，版本取 `AirTTYProtocolHandshake.local.protocolVersion`（不得手写字面量）。同步 `AutonomySettingsTests.swift`：断言模板含该头且值等于本地协议版本；再加一个真实 socket 测试（复用现有 mock server 方式）证明该 curl 命令被接受。
- **`scripts/e2e/lib/conn.sh`** 与 **`mesh/internal/testkit/e2e/{conn_shared_transport_test.go,conn_maintenance_test.go}`**：先 hello、每个请求带头。Go 端复用 `proto.SetControlRequestHeaders` / `proto.ValidateControlHello`；shell 端集中在 `conn.sh` 一个函数里，版本取自运行 `airtty` 或 hello 响应，不在多处手写。至少跑一次 `scripts/e2e/selftest.sh`（若环境不允许，写明原因并给出可替代的执行证据）。

## 2 · 简化 `ConnectionEventStore` 的重新协商恢复（可维护性）
现在用 `readerGeneration` + `renegotiationToken` 两个计数器处理 SSE 读循环与 `renegotiate()` 的竞态，逻辑分散、难以维护。改为**以协商器状态为唯一事实来源**：
- SSE 读循环遇到 `upgradeRequired` 就退出并发布 `protocolError`，不判断 token。
- 事件存储订阅 `AirTTYControlNegotiator.updates()`：状态从 `upgradeRequired` 变为 `compatible/degraded` 时，清除 `protocolError` 并（若没有读循环）启动一个读循环；同一时刻只允许一个读循环（`reader == nil` 判断在同一 actor 内完成即可）。
- `ConnectionClient.renegotiate()` 只调用协商器，不再直接调用 `events.resumeAfterRenegotiation()`；删除 `resumeAfterRenegotiation`、`readerGeneration`、`renegotiationToken`、`nextEventReadContext` 及相关分支（结果中逐个列出）。
- 现有 5 项 `renegotiate` 测试全部保留并通过。

## 3 · 测试去掉 sleep
`ConnectionControlNegotiationTests.swift` 中 `Task.sleep(300 ms)`（证明「不调用时零请求」）与 `Task.sleep(30 ms)`（让第二个调用「有机会」进入）都依赖时间。改为确定性：
- 零请求：在发布 `upgradeRequired` 后执行若干必然立即失败的业务调用，断言请求计数不变；不等待时间。
- 并发：用测试替身在协商器内部第二个调用挂上 `flight` 后发出信号（例如替身计数 `ensure` 进入次数或暴露测试钩子），再放行第一个连接。

## 验收
- `cd mesh && go vet ./... && go test -count=1 ./...`
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-11-spm`
- `./scripts/test-all.sh` 结论 **PASS**，result 写 summary 路径。
- `git grep -n "renegotiationToken\|readerGeneration\|resumeAfterRenegotiation"` 为 0；`git grep -n "Task.sleep" Packages/SSHMonKit/Tests/SSHMonCoreTests/ConnectionControlNegotiationTests.swift` 为 0。
