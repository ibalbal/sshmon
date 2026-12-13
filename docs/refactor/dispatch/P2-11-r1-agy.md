你是 agy（AirTTY 重构的执行代理），执行 AirTTY 重构任务 **P2-11 返工 1**。上一轮实现保留在工作区（未提交，基线 HEAD）。先读审查 `docs/refactor/cards/P2-11.review.md`、上一轮执行方（Codex）的 `docs/refactor/cards/P2-11.result.md` 与 `P2-11.progress.md`、契约 `docs/refactor/cards/P2-11-interface.md` A.6（本轮新增「退出 upgradeRequired」一条）。

**执行方说明**
- 不要 commit；保留上一轮全部改动，只做下面两项，不扩大范围。
- 允许修改：上一轮卡片的文件范围，另加 `mesh/e2e_integration_test.go`、`App/Tests/SSHMonAppTests/MeshAppTests.swift`（只做协议迁移）、`docs/refactor/cards/P2-11.{progress,result}.md`（result 新增「返工 1」一节）、`docs/refactor/phase-2-evidence/p2-11-r1-*`。不得修改契约。
- 构建目录 `.build/p2-11*`；真实 socket、race、`./scripts/test-all.sh` 在沙箱外运行；不设夹具环境变量。

## 1 · 迁移两处测试调用方
- `mesh/e2e_integration_test.go`：`doUnixJSON` 及该文件的 SSE、101 客户端都先 hello、每个请求带 `AirTTY-Protocol`，复用生产的请求构造（例如 CLI 的 `controlClient` 或 proto 的常量与 helper），不要在测试里再写一份版本比较或头部拼装逻辑。
- `MeshAppTests.swift`：mock server 补 `GET /v1/conn/hello` 与 `AirTTY-Instance` 响应头（复用 SSHMonKit 测试里已有的 hello 夹具方式），不改断言含义。
- 全仓库再查一遍：`git grep` 所有直接对控制 socket 发请求的测试与工具（含 scripts/），列出清单并说明每处已迁移或为何豁免（helper 内部路径、meshControl）。

## 2 · `renegotiate()`（契约 A.6）
- `AirTTYControlNegotiator` 增加 `renegotiate()`；`ConnectionClient` 与 `MeshIPCClient` 公开同名方法；`FakeConnectionService` 同步。
- `upgradeRequired(localNetd)` → `unnegotiated` → 一次 hello；`target: app` 直接抛原错误且不发请求；其他状态下等同 `ensure()`。不自动循环、不定时。
- 测试：旧 netd（hello 404）→ `upgradeRequired(localNetd)` → 换成新 netd 脚本 → 不调用时零请求 → 调用一次 → `compatible`，SSE 重新建立；`target: app` 时零请求；并发两次 `renegotiate()` 只发一次 hello。

## 验收
- `cd mesh && go vet ./... && go test -count=1 ./...`
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-11-spm`
- `./scripts/test-all.sh` 结论必须为 **PASS**；result 写 summary 路径。
