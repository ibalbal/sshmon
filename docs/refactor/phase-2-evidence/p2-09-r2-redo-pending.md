# P2-09-R2 未完成项 / 风险（Swift 子代理，2026-12-15）

1. **iOS / macOS 构建使用预构建 pre-R1 Go mobile core**：Go 子代理同时在改 `mesh/**`，本轮 `build-ios.sh` 以 `SSHMON_USE_PREBUILT_MOBILE_CORE=1` 运行；macOS 全量测试在 scratch 树中把 mesh 固定到 pre-R1。Swift 与 Go 的端到端（真实 netd 校验证明头 / configVersion / revoke）需主代理在 Go 合入后用 `./scripts/test-all.sh` 验证。
2. **macOS App 全量 2 个失败**（380 tests）：`testTerminalSemanticFileClickToSFTPEditorAtLineAndLocalhostOneClickForward`（Quick Look 临时目录清理 ENOENT，单独重跑仍失败，未触及本卡文件）与 `testManagedPTYKeepsInputResponsiveAndReportsItsOwnRoute`（全量负载下 3 s 超时，单独重跑通过）。基线未跑 macOS App 全量，无法给出基线对照；需主代理在 test-all 中确认。
3. **RED 为编译期 RED**：新测试依赖的 R2 API（AirTTYAuthSnapshot / AirTTYAuthGrantCoordinator / FleetCredentialVault 等）在基线不存在，基线上无法编译，故 `p2-09-r2-redo-red-swift.log` 为编译失败；行为级 RED 以被删除/改写的旧测试断言（Point3 以 sessionID 作授权、S8 credentialsNotAllowed）为证。
4. **macOS 钥匙串未做不可变修订**（见质询 Q3）。
5. **iOS accountScope 恒为 local**（见质询 Q4）；账号层落地后接入。
6. **iOS FleetStore 级 committer 未在模拟器上端到端驱动**：模拟器驱动直接测 `FleetCredentialVault` / `commitConfirmedPassword` 原语（FleetStore 依赖整个 iOS App 模块，独立 swiftc 驱动无法链接）；FleetStore 仅做薄转发（registry 校验 → vault.commitConfirmedPassword → publish + GC）。
7. **激活判定依赖首帧 engine**（见质询 Q1 / Q2）。
