# NETD-lwcr-parser-fix · `launchctl print` 缩进分帧解析器结构性修复

2026-12-27 · 基线 `ef6f1395` · 审查结论 [NETD-lwcr-parser-fix-review-codex.last.md](../dispatch/NETD-lwcr-parser-fix-review-codex.last.md)

## 做了什么

- **结构性替换 `SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState`（`App/macOS/Mesh/DaemonLaunchAgentController.swift`）**：
  - 将脆弱的 `depth: Int` + `!trimmed.contains(" => ")` 花括号深度启发式，替换为贴合 `launchctl print` 真实输出格式的四态缩进分帧状态机：
    - `ParseBlockState`：`beforeRoot` / `inRoot` / `inSubBlock` / `afterRoot`；
    - `LineIndent`：`root`（0 前导空白）/ `topLevel`（精确 1 个 `\t` 后接非空白）/ `nestedTabs`（`>= 2` 个前导 `\t`）/ `malformed`（前导空格或单 `\t` 后接空白）。
  - 根块仅在 column 0 打开（`<target> = {`，不含 `=>`）并仅在 column 0 关闭（`}`）；顶层字段与顶层子块（`\t<key> = {`、`\t{`）位于 1 个 `\t`，顶层子块仅由对应的 1-tab `\t}` 关闭；子块内所有 `>= 2` Tab 行（包括 macOS `27.2.1` `LWCR = { "reqs" => { "cdhash" => { "$in" => [ 0 = \t\t\t\t] } } "vers" => 1 ... }` 与 `environment = { TRICKY_OPEN => value = { ... }`）统一作为不透明块体忽略，单行空块（`\tfoo = {}` / `\tfoo = { }` / `\t{}`）及标量内嵌 `= {` 不会误开子块。
  - 所有非法缩进（前导空格、`\t `）、子块内 column-0 提前 `}` 或未缩进/1-tab 非 `}` 续行、未闭合子块、截断、根块后尾部内容、重复顶层键及 `pid`/`state`/`job state`/exit 76 矛盾均保守 fail-closed 返回 `.indeterminate`。
  - 保持文件精确为 `500` 行，符合 `scripts/check-apple-standards.sh` 的硬上限（`<= 500`）。
- **补齐单元测试（`App/Tests/SSHMonAppTests/DaemonLaunchAgentJobParsingTests.swift`）**：
  - `parsesMacOS27FullLWCRSampleAsSpawnFailed`：脱敏完整 macOS `27.2.1` `launchctl print` 样本（含原样 `LWCR = { "reqs" => { "cdhash" => { "$in" => [ 0 = \t\t\t\t] } } ... }`、`runs = 5079`、`last exit code = 78: EX_CONFIG`、`job state = spawn failed`）准确解析为 `.spawnFailed(runs: 5079, lastExitCode: 78)`。
  - `parsesMacOS27RunningLaunchAgentWithNestedLWCRBlock`：运行态 LaunchAgent + 嵌套 `LWCR` + `environment` 箭头花括号 + `resource coalition` 干扰字段准确解析为 `.running(identity)`，保护 `verifyOwnership`。
  - `handlesEmptyBlocksAnonymousSubBlocksAndEmbeddedOpenBraceScalars`：单行空块、空多行子块、匿名 1-tab 子块、多层 `=> {` 嵌套及标量值内嵌 `= {`。
  - `rejectsMalformedIndentationAndUnclosedSubBlocks`：22 组参数化反例，覆盖未闭合 `LWCR` 块在 0-tab `}` / EOF / 后续 1-tab 字段或子块碰撞、孤立 1-tab `\t}`、错误缩进 root/close、非法缩进混入矛盾字段（`\t pid = 1234`、`  pid = 1234`、重复 `state`、`last exit code = 76`、未闭合 `LWCR = {`）及子块内未缩进/空格/1-tab 续行的保守拒绝策略。
- **补齐端到端 `AirTTYNetdLifecycle` 回归测试（`App/Tests/SSHMonAppTests/NetdLoginFaultRecoveryTests.swift`）**：
  - 新增文件私有 `LaunchctlPrintFixtureAgentService`，将原始 `launchctl print` stdout 注入真实 `SystemDaemonLaunchAgentService.currentJobState()`（完整走通生产解码与解析路径）并委托真实 `matchesPeer`。
  - `testMacOS27LWCRSpawnFailedFallsBackToWithAppViaRealParserInsteadOfIndeterminateLoop`：证明 macOS `27.2.1` `LWCR` + `exit 78` 样本经真实解析器触发第 2 次复核探针（`printCalls >= 2`）并干净回退到 `.withApp` 子进程（0 次 `register`、0 次 `kickstart`、1 次子进程启动、保留后台受限提示），不再卡死在 `.indeterminate`。
  - `testMacOS27LWCRRunningLaunchAgentVerifiesManagedOwnershipViaRealParser`：证明运行态 LaunchAgent 输出 `LWCR` 时经真实解析器通过 `verifyOwnership`，准确提交 `.managed`（0 次子进程、0 通知），不再退化为外部/仅附着模式。

## 删了什么

- 删除 `SystemDaemonLaunchAgentService.ParseBlockState.inRoot(depth: Int)` 关联值及基于 `!trimmed.contains(" => ")` 的嵌套花括号深度计数逻辑（`App/macOS/Mesh/DaemonLaunchAgentController.swift` 原第 182、206–215 行），统一替换为 `ParseBlockState.inRoot` / `.inSubBlock` 与 `LineIndent` 缩进分帧状态机。

## 测试命令与输出摘要

1. **规范与未接线钩子检查**：
   - `./scripts/check-unwired-hooks.sh` -> `PASS: All non-allowlisted optional hooks are wired (151 scanned, 139 wired, 12 allowlisted across 825 files).`
   - `bash scripts/check-apple-standards.sh` -> `PASS: All Apple development standard checks passed (with 31 advisory warning(s))!`（`App/macOS/Mesh/DaemonLaunchAgentController.swift` 500 行 `<= 500` 硬上限）
   - `git diff --check ef6f1395..HEAD` -> 退出码 `0`（无空白/冲突标记错误）
2. **macOS 定向测试（Direct 轨，Debug，临时 `-derivedDataPath /tmp/dd-netd-lwcr`，测后立即 `rm -rf /tmp/dd-netd-lwcr`）**：
   - 命令：
     ```sh
     python3 scripts/sync-signing-config.py
     CLANG_MODULE_CACHE_PATH=/tmp/dd-netd-lwcr/modcache \
     SWIFTPM_MODULECACHE_OVERRIDE=/tmp/dd-netd-lwcr/modcache \
     CFFIXED_USER_HOME=/tmp/dd-netd-lwcr/user \
     SSHMON_SKIP_PREACTION_SYNC=1 \
     TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/dd-netd-lwcr/data \
     TEST_RUNNER_CFFIXED_USER_HOME=/tmp/dd-netd-lwcr/data \
     TEST_RUNNER_TMPDIR=/tmp/dd-netd-lwcr/data \
     xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
       -destination 'platform=macOS' -derivedDataPath /tmp/dd-netd-lwcr \
       -clonedSourcePackagesDirPath /tmp/dd-netd-lwcr/SourcePackages \
       -packageCachePath /tmp/dd-netd-lwcr/PackageCache \
       -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
       AIRTTY_MAC_BUNDLE_ID=com.airtty.isolation-host CODE_SIGNING_ALLOWED=NO \
       ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 \
       CLANG_MODULE_CACHE_PATH=/tmp/dd-netd-lwcr/modcache \
       -only-testing:SSHMonAppTests/DaemonLaunchAgentJobParsingTests \
       -only-testing:SSHMonAppTests/NetdLoginFaultRecoveryTests \
       -only-testing:SSHMonAppTests/MacDaemonLifecycleTests test
     ```
   - 最终结果（P1/P2 修复后复验，`** TEST EXECUTE SUCCEEDED **`）：
     - `MacDaemonLifecycleTests`：`47/47` 通过（0 failures，22.180s；注：前一次并行高负载构建中 `testUnresponsiveChildRestartClosesThePipeAndRelaunches` 偶发超时，紧接全套 `test-without-building` 复跑 47/47 全通过）
     - `NetdLoginFaultRecoveryTests`：`9/9` 通过（0 failures，7.999s）
     - `DaemonLaunchAgentJobParsingTests`：`28/28` 通过（0 failures，0.027s；含 `rejectsMalformedIndentationAndUnclosedSubBlocks` 22 组参数化用例）
     - 合计：**56 XCTest + 28 Swift Testing = 84/84 PASS（0 failures）**；`/tmp/dd-netd-lwcr` 已删除。

## Codex 6.3 只读对抗审查

- 工具与模型：`/opt/homebrew/bin/codex exec -m gpt-6.3-astra -c model_reasoning_effort=high -s read-only`
- 第 1 轮：`REJECT (P0: 0 | P1: 1 | P2: 1)` — 指出 `lineIndent` 将非法空格/Tab+空格缩进与合法 `>=2` Tab 合并为 `.indented` 导致错误缩进矛盾字段可能被忽略（P1），以及子块内未缩进多行续行边界未显式覆盖（P2）。
- 第 2 轮（修复 P1 拆出 `LineIndent.nestedTabs` vs `.malformed` 并补齐 9 组反例测试后）：**`APPROVE (P0: 0 | P1: 0 | P2: 0)`**，完整结论留档于 [NETD-lwcr-parser-fix-review-codex.last.md](../dispatch/NETD-lwcr-parser-fix-review-codex.last.md)。

## 未完成项与范围说明

- 本卡仅在隔离工作树中完成了定向验证与只读对抗审查；全量双轨门禁（`./scripts/test-all.sh --track direct` / `--track mas`）与 MacBook Neo 实机 BTM/LWCR 状态复位及实机验证由统筹在合入阶段统一安排。
- 共享工作树继承了上游未提交文件（`Packages/`、`mesh/`、`docs/`、`.agents/` 等），本卡严格未触碰且未纳入提交。
