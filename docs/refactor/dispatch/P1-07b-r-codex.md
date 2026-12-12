你是 Codex，执行 AirTTY 重构任务 **P1-07b 返工：「只走中继」开关收敛到 magicsock 一处，撤回无关重构**。

**执行方说明**
- 工作区中有 P1-07b 未提交的成果，在此基础上修改，不要整体回退，不要 commit，不要修改 P1-00。
- 允许修改的范围与 `dispatch/P1-07b-codex.md` 相同。构建和测试缓存放在 `.build/p1-07b-r*`。

## 审查结论（Claude 2026-12-12）
- 功能与测试方向正确。
- 存在两个问题：
  1. `relayOnly` 的判断分散在 daemon.go、lan_discovery.go、daemon_status.go 等处二十多个分支。其中多数在 magicsock 已切断直连之后是多余的。
  2. 夹带了与开关无关的重构，且改变了开关关闭时的行为。

## 1 · 判断收敛
**magicsock 是唯一切断点。** 开启开关后，由它保证：
- 丢弃 SMDC disco 包和直连 QUIC 包，保留 SMUR 中继包；
- 拒绝直连写出；
- `VerifiedUDPPath`、`VerifiedUDPAddr` 永远返回无；`WaitDirectAddr` 立即返回 `errDirectDisabled`；
- **`StartPunch` 自身在开头返回**，调用方不再判断；
- 不启动 disco worker。

**daemon 只保留以下几处，每处须有一句注释说明为什么 magicsock 覆盖不到：**
1. 启动时读取环境变量、打警告日志，并传给 magicsock（一处）；
2. `effectiveDirectOnly`：调试开关压过 `DirectOnly`（一处，`UpdateNetPreferences` 中的警告可以保留）；
3. `getOrDialPeer`：中继失败后不进入第 3 步的直连等待，直接返回错误（一处）；
4. `UpgradePeerToDirect`（显式 API）：直接返回 `errDirectDisabled`，避免空等 2.5 s（一处）。

**其余 daemon 和局域网发现中的 `relayOnly` 判断全部删除。** 删除后若某条路径会出现可见的延迟或错误日志，先说明原因；确有必要时，在 magicsock 内解决，不回到调用方去加判断。

**验收**：`git grep -n "relayOnly()" -- mesh/netd ':!*_test.go'` 的结果只剩上述 4 类调用点，逐条列出。

## 2 · 撤回无关重构（开关关闭时，行为必须与 HEAD 完全一致）
- 恢复 `triggerHolePunch`、`triggerHolePunchForUpgrade` 的原名和原逻辑，删除 `requestPeerPunch`，以及新加的 `signalConnected` 条件和错误日志。
- 删除 `tryDirect` 闭包，恢复三段原有拨号代码。只允许在原代码上加必要的开关判断，按第 1 节，这类判断应当为 0。
- 恢复 `readUDPLoop` 的分支顺序、缓冲区复制和释放写法；本卡只需在 SMDC 和直连 QUIC 分支前，加一个跳过判断。
- 恢复被改写的注释（`prewarmPeerDirectPaths` 等），以及 `prewarmPeerDirectPaths` 中 `ctx` 检查的原写法。
- **验收**：`git diff HEAD -- mesh/netd` 中，与开关无关的改动行为 0。逐个文件说明 diff 中每一处改动都是为开关服务的。

## 3 · 测试
- 保留现有的单元测试和双节点集成测试，并按新结构调整。
- 新增一项：开关关闭时，`StartPunch`、`VerifiedUDPAddr`、拨号流程的行为与 HEAD 一致；现有测试全部通过即可证明，需在结果中点名是哪些测试。
- `cd mesh && go vet ./... && go test ./...`，以及 `-race` 跑 netd 包。

## 验收（追加到 `P1-07b.result.md` 的「返工」一节）
- 第 1 节的调用点清单；第 2 节的逐文件 diff 说明；测试输出；质询。
