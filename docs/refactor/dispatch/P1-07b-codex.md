你是 Codex，执行 AirTTY 重构任务 **P1-07b：netd 增加仅调试用的「只走中继」开关**。

**执行方说明**
- HEAD 为本卡的派发提交，工作区干净。不要 commit，不要修改 P1-00。
- 允许修改：
  - `mesh/netd/**`；
  - `mesh/README.md`（只加调试开关一节）；
  - `scripts/e2e/conn-mesh-relay.sh` 和 `scripts/e2e/lib/conn.sh`（只改与本开关相关的说明）；
  - `docs/refactor/phase-1-evidence/p1-07b-*`；
  - `docs/refactor/cards/P1-07b.result.md`。
- Go 构建和测试缓存放在 `.build/p1-07b*`。
- 若 P1-07a 仍在执行，不得修改 `mesh/connsvc/**`、`mesh/conn/**`（见 `docs/refactor/cards/ACTIVE.md`）。

## 背景
P1-07 场景 ④ 需要稳定复现 Mesh 中继路径。目前只能靠真实网络让直连打不通，结果没法重现。用户 2026-12-12 裁定，参照 Tailscale 的 `TS_DEBUG_ALWAYS_USE_DERP`，加一个只供调试用的环境变量。

## 要求
1. **开关**：
   - 环境变量 `AIRTTY_DEBUG_RELAY_ONLY=1`，netd 启动时读取一次，运行期间不变；
   - 未设置时行为与现在完全一致；
   - 开启时，netd 启动日志打一条醒目的警告。
2. **语义**：开启后，本端永远不建立直连路径，到所有对端都只走中继。至少覆盖以下几处：
   - `daemon.go` 拨号流程的第 1、1.5、3 步，以及第二次中继尝试前的直连检查；
   - 从中继升级为直连的流程（`triggerHolePunchForUpgrade` 及相关）；
   - 对端主动发来的打洞和 disco 探测：不应答，或不把对端地址验证为直连，必须保证对端也无法和本端建立直连。
   - 判断集中在一处，例如 netd 中的一个 `relayOnly` 字段或方法，各处只读取它。不得在每个调用点分别读取环境变量。
3. **与 `DirectOnly` 冲突**：两者同时开启时，以调试开关为准，并在日志里写明。
4. **可见性**：
   - 路由照常由 `classifyPeerRoute` 判为 `meshRelay`，徽标自然显示中继；
   - 不新增 UI，不新增 API 字段，不改 Q52；
   - 不得用于生产配置，`NetPreferences` 中不加这一项。
5. **测试**：
   - 单元测试：开关开启时拨号只走中继；对端打洞不会让本端进入直连；从中继升级为直连不会发生；开关关闭时行为不变。
   - 如有现成的双节点集成测试（例如 `e2e_integration_test.go`），加一个只走中继的用例，断言 `route.kind == meshRelay`。
6. **使用说明**：
   - 在 `mesh/README.md` 写明如何对由 App 启动的 netd 开启这个开关（例如 `launchctl setenv` 加重启 netd，或其他不改系统网络配置的方式），以及如何关闭；
   - `conn-mesh-relay.sh` 的注释提到这个开关。

## 硬性要求
- 不修改系统网络配置；
- 由事件驱动：不得轮询，不得用 `sleep` 等待；
- 不得用 `try?` 或忽略错误的方式吞掉错误；
- `go vet` 通过，Go 文件行数豁免只允许减少。

## 验收（写 `P1-07b.result.md`）
- 改动点清单，以及「判断集中在一处」的说明；
- 新增测试和全量测试的输出：`cd mesh && go vet ./... && go test ./...`；
- 使用说明的位置；
- 质询。
