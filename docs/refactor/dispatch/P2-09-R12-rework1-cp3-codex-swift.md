# 分卡 · Swift 端（原 R2-W）检查点 3

先读并遵守 `/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-R12-rework1-cp3-codex-common.md`（以下称「公共说明」）。

- 只写：`App/**`、`Packages/SSHMonKit/**`，以及证据 / 报告 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-*`（沿用 R2W 前缀）。不得改 `mesh/**`（另一个 Codex 进程在改 Go）、`scripts/**`、其他 `docs/**`。
- wire / golden 以 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R1W-k24-types.md`（含变更记录）、`p2-09-r12-rw1-R1W-k1-wire.md` 与 `mesh/conn/WIRE.md` 的最新内容为准；Go 端仍在同时修改，冲突或缺失时停下报告。
- 验证命令：`swift test --package-path Packages/SSHMonKit`（含真实 netd 集成，需在 bash 中先 source Go 1.25 工具链，见公共说明）；iOS 模拟器 runner：`AIRTTY_R2_PRODUCTS=$PWD/.build/rw1-r2w-dd/Build/Products/Debug-iphonesimulator App/Tests/Prototypes/run-ios-p209-r2.sh BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2 <输出目录>`（先用 xcodebuild `-derivedDataPath .build/rw1-r2w-dd` 构建 SSHMonIOS 模拟器产物）；macOS `xcodebuild ... test` 用 `-derivedDataPath .build/rw1-r2w-mac-dd`。macOS App 测试需要屏幕解锁。

## 中断时已知进度
Claude 子代理在检查点 3 中途停下（最后一句：「Now rewrite the exec/monitor start and loops.」）。已出现改动：`AirTTYControlProtocol.swift`、`AirTTYAuthGrant.swift`、`ConnectionClient+Authorization.swift`、`ConnectionWireTypes.swift`、`AirTTYClientStreamHandles.swift`（均在 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/`）。当前已知失败：`ConnectionNetdIntegrationTests.testPlanPTYRoundTripAndExecAgainstRealNetd`「Exec stream did not start with a route」——真实 netd 已在 exec 首帧前发 auth 帧 5，Swift 消费是本检查点的事，必须闭合。

## 检查点 3 任务（Swift）
1. **K2/K3 协调器接入**：409 `needsSSHAuthorization` 只在授权协调器内消费、每次操作至多转换一次；peer 卸载零取材；有明确跳板链的直接进协调器；后台无交互权限进入明确的「等待授权」状态。
2. **K4 结果消费**：PTY `session` 字段、exec 帧 5、monitor auth 行、SFTP 等待 SSE 结果（含无 Offer、借用 SFTP、SSE 重连与快照、终态先到、101 后授权失败均不重放）、维护操作 2xx；删除「首字节即激活」；缺失 / 重复 / 乱序结果不激活并 revoke 该 Offer。
3. **K6 重试矩阵**：删除 `ConnectionClient+Authorization.swift` 中 `.authRequired` / `.policyDenied` 一律淘汰并重认证的分支；`transportRecovering` 不撤销 Handle；三条件自动重认证（原因 / 交互策略 / 无副作用），每次用户操作至多一次。
4. **K7-6**：记住密码依据 `authOutcome`（`passwordAccepted` / `hopPasswordAccepted` 含该 hopId）+ 原始绑定与 `credentialRevision` 未变 + 用户明确选择；prompt 路径的 `passwordConfirmation` 同一依据。
5. **K9-7 来源分组**：macOS 测试连接 / 部署公钥接入注册表；显式覆盖（OneTimeOverride）必须实际认证且**每次动作新修订**（修检查点 1 报告的 OneTimeOverride 与已保存记录共用修订问题）；leader 取消结束同轮等待者。
6. **K9-9** 调用方迁移与观察者解绑；能力 `conn.authOutcome`（缺失时零取材）。
7. **主代理裁定（检查点 2）**：把 iOS `FleetStore` 的注册表 / 迁移 / 保存接线抽成 runner 可编译的小类型，并加执行级场景（验收要求覆盖实际 `FleetConfigurationStore` / `FleetStore+Targets` / 编辑器调用链）。
8. 修 `P209Rework1MacAuthTests` 写进程级 `SSHIdentityRegistry.shared` 导致的测试间无隔离。

## 通过条件（Swift 部分，返工卡检查点 3）
HOST_SSH 有 / 无跳板、旧编辑器、旧 SFTP、完整父链及解析失败（P0-6；悬空跳板引用由目标构造按解析失败拒绝）；真实 QuickConnect 跨入口、人工覆盖不被 agent 替代、未采用密码零保存（P1-5）；能力缺失零取材；两端对错误、激活、重试矩阵结论一致；SSHMonKit 全量（含真实 netd 集成）全绿；macOS SSHMonAppTests 全绿（direct）；MAS 测试构建通过；iOS 模拟器 runner 全绿；`scripts/check-unwired-hooks.sh` PASS。

## 报告
`docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp3.md`。
