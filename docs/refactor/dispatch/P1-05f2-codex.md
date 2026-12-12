你是 Codex，执行 AirTTY 重构任务 **P1-05 5f 阶段二：设置页状态事件（Q51）+ 删除作废原型 + P1-05 结果文件**。这是 P1-05 的最后一步。

**执行方说明**
- HEAD 为本卡的派发提交（父提交 `88dbad0`），工作区干净。不要 commit。
- 允许修改的范围：
  - `mesh/netd/**`、`mesh/connsvc/**`、`mesh/conn/**`，限 A 组；
  - `App/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`；
  - `scripts/unwired-allowlist.txt` 和行数豁免表，只允许减少；
  - `docs/refactor/design/mas-local-terminal/**`，只允许删除；
  - `docs/refactor/phase-1-evidence/p1-05f2-*`；
  - `docs/refactor/cards/P1-05.progress.md` 和 `docs/refactor/cards/P1-05.result.md`。
- 不得修改 P1-00，Q51 已由 Claude 写入。
- 构建目录统一放在 `.build/p1-05f2*`，测试结束后删掉用完的 xcresult。

## 背景（用户裁定，2026-12-12）
- App Store 版 Mac 的发布推迟到后期，本机终端组件随之推迟，见 BACKLOG 中「MAS 发布（未排期）」一行。
- 本卡**不**处理 MAS 本机终端。现有的 MAS 构建仍须编译通过，`test-all.sh` 照常覆盖。
- 5f 阶段一的文件夹授权原型已作废。

## A · 设置页状态事件（Q51）
- 背景：5f 阶段一删除了 `MeshDaemonController.pollTask`，但 netd 没有「状态已变化」的事件，账号、对端、转发等状态在后台变化时，设置页不会刷新。
- 做法：按 P1-00 Q51 实现。
  - netd 状态变化时，只在一处向 connsvc 的事件中心发布 `daemonStatus`。凡是会改变 `GET /v1/status` 结果的地方，都要经过这一处。
  - Swift 的 `ConnectionEventStore` 把它作为一个事件暴露出去。
  - `MeshDaemonController` 订阅这个事件，收到后重新读取一次状态。直装版（Unix socket）和 MAS 版（cbridge）都用这一套代码。
- 同步更新 golden 契约，Go 和 Swift 两侧的契约测试都要通过。
- 不得恢复轮询，不得按页面可见性启停定时器，不得在事件里携带状态内容来让 App 自行拼装。

## B · 删除作废原型
- 删除：
  - `App/macOS/Prototypes/AirTTYLocalFolderAuthorizationPrototype.swift`；
  - `App/Tests/Prototypes/AirTTYLocalFolderAuthorizationSnapshotHost.swift`；
  - `docs/refactor/design/mas-local-terminal/` 整个目录；
  - 以及它们在工程文件和测试中的引用。
- `git grep -n "LocalFolderAuthorization"` 在 `App/` 和 `Packages/` 下结果必须为 0。

## C · P1-05 结果文件
写 `docs/refactor/cards/P1-05.result.md`，按 AGENTS.md 第 7 条写：
- 做了什么、删了什么：5a 至 5f 各步，以各步提交为准；
- 测试命令与完整输出摘要；
- 证据路径；
- 未完成项。

未完成项必须如实列出：
- MAS 本机终端推迟到「MAS 发布」，依据是用户 2026-12-12 的裁定；
- 跨设备冒烟录屏推迟到 P1-07；
- `P1-05.md` 的 DoD 中其他尚未满足的条目。

逐条对照 `P1-05.md` 的 DoD，每条注明「完成，附证据路径」或「未完成，附原因和去向」。

## 硬性要求
- Swift 文件不超过 500 行（豁免表只允许减少）。Swift 6 严格并发，不新增依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 由事件驱动：不得轮询、用 `sleep` 等待或计数重试；不得用 `try?` 吞掉决定结局的错误。
- `scripts/check-unwired-hooks.sh` 必须通过。

## 验收（写进 `P1-05.progress.md` 的「5f 阶段二（Codex）」一节）
1. **Q51 发布点**：列出 Go 中全部状态变化点，以及它们如何都经过那一个发布点。附测试：分别在直装版和 cbridge 下，制造一次状态变化，验证 App 只因为这个事件才重新读取状态。
2. **扫描结果**：`git grep -nE "pollTask|Timer\.|asyncAfter|Task\.sleep" App/macOS/Mesh` 的输出，以及对每一处的说明。
3. **B 组**：删除清单和扫描输出。
4. **全量测试**：
   - `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿；
   - `cd mesh && go vet ./... && go test ./...` 通过。
5. **结果文件**：`P1-05.result.md` 的路径。
6. **质询**：与本卡或 Q51 不一致的地方先写在这里，不得自行改契约。
