# P2-0506-confirm-target · 确认动作绑定目标 + 首次附着前忘记 + 粘贴输入跟随 交付报告

> 对应任务卡：`docs/refactor/cards/P2-0506-confirm-target.md`（含 2026-12-22 追加与追加 2）
> 遵循规则：`docs/refactor/cards/AGY-CODE-RULES.md`
> 工作区：`/Users/y/data/ios/sshmon-wt/p2-confirm-target`（未触碰主仓库、其他 worktree 与 `App/**`；未读 `.git`，未运行 `git`，未执行 `kill`/`pkill`）

---

## 0. 设计说明（对照 `AGY-CODE-RULES.md` §0）

- **卡的方案**：新增 `currentAttachmentIdentity: TerminalAttachmentIdentity?`（复用 `TerminalWriteTarget` 字段，旁观者可用）与 `TerminalForgetOutcome.targetChanged`；新增 `forget(terminating: true, expecting:)` 并删除不带 `expecting` 的 `forget(terminating: true)`，同时保留 `forget(terminating: false)` 签名；追加 1 改用 authority 已提交槽位判断可删存档；追加 2 让 `deliver(.paste…)` 与 `paste(_:)` 共用 `inputFollow()`。
- **我们的方案**：在 Swift 中 `forget(terminating: Bool)` 是单个函数，语言没有仅接受 `false` 的字面量类型，保留 `forget(terminating: false)` 会必然保留 `forget(terminating: true)` 可编译入口。因此我们彻底删除 `forget(terminating: Bool)`，收敛为唯一强类型入口 `public func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome`（`.historyOnly` / `.terminating(expecting: TerminalAttachmentIdentity)`），并让 `TerminalWriteTarget` 组合 `public let identity: TerminalAttachmentIdentity` 转发 `sessionID` / `attachmentID` / `generation`；同时在所有者 `TerminalSessionInputGate` 上提供 `AttachmentIdentityStamp` 校验（不要求写权限，覆盖未发布的 delivered 换壳），并在 `CloseSettlementBox` 上记录附着目标以保住与并发 `detach()` 合并的既有不变量。
- **为什么更好**：无目标结束进程和无意义的 `(terminating: false, expecting:)` 在编译期均不可表达；与 `TerminalSessionCore` 既有的枚举请求风格（`TerminalInput`、`TerminalScrollRequest`、`TerminalSelectionRequest`、`TerminalDeliveryRequest`）统一；消除了 `pendingForget` 和 `performForget` 的 `Bool` 标志与重复字段。
- **代价**：既有的 `core.forget(terminating: false)` 调用点需迁移为 `core.forget(.historyOnly)`（`SSHMonCoreTests` 全部 11 个测试文件已在本卡迁移完毕；`App/**` 不在本卡范围，§5 已逐处列出供后续平台块集成迁移）。

---

## 1. 改动文件清单（全部 Swift 文件 ≤ 500 行）

### SSHMonCore 生产文件（修改 8 个，均为 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/` 下的直接所有者）

| 文件 | 行数 | 改动摘要 |
| --- | ---: | --- |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTypes.swift` | 370 | 新增 `public struct TerminalAttachmentIdentity: Sendable, Equatable`（`sessionID`、`attachmentID`、`generation` 及内部 `AttachmentIdentityStamp`），位于 `TerminalCloseOutcome` 之前，避开 `05C-A` 搜索类型区域 |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointTypes.swift` | 144 | 新增 `public enum TerminalForgetMode`（`.historyOnly` / `.terminating(expecting:)`）；为 `TerminalForgetOutcome` 新增 `case targetChanged`（该枚举定义在此文件而非 `TerminalSessionTypes.swift`） |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift` | 454 | 新增内部值类型 `AttachmentIdentityStamp`（`attachEpoch`、`handleID`、`sessionID`、`generation`、`generationEpoch`，不含 `permissionEpoch`/`inReplay`/`connectionEpoch`）；为 `WriteAdmissionStamp`/`WriteAdmission`/`WriteAdmissionSnapshot` 提供 `attachmentStamp`、`currentAttachmentStamp`、`captureAttachmentIdentity(from:)`、`matchesAttachmentIdentity(_:)`，供旁观者与控制器共用并即时感知未发布的换壳/重附着 |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDelivery.swift` | 87 | `TerminalWriteTarget` 组合 `public let identity: TerminalAttachmentIdentity` 并转发三字段（零重复）；`deliver(.paste…)` 传入 `follow: inputFollow()`，`.text`/`.bytes` 保持 `follow: nil` |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputs.swift` | 197 | `inputFollow()` 由 `private` 调整为 `internal` 供 `TerminalSessionDelivery.swift` 复用同一判定；`enqueueInput` 消费 `TerminalSessionWriteQueue.CommitResult`，使接受的 `.delivery(.paste…)` 与 `paste(_:)` 走同一 `parserQueue` 备用屏判定与 `follow()` 调度 |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionWriteQueue.swift` | 377 | `commit(_:encode:)` 返回 `CommitResult`（`.notAccepted` / `.accepted(userInput: TerminalInputKind?)`），既保持 `.delivery` 不向活动探测器误报 `.userInput`，又让 `enqueueInput` 仅在投递被真正接受入队时触发 `follow` |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift` | 482 | `pendingForget` 类型由 `(Bool, Task<...>)` 升级为 `(mode: TerminalForgetMode, task: Task<...>)`；`failedRemoval` 升级为 `FailedCheckpointRemoval?`（绑定重试许可与原终止目标） |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionLifecycle.swift` | 464 | 新增 `public var currentAttachmentIdentity: TerminalAttachmentIdentity?`、`matchesCurrentAttachment(_:)`、`FailedCheckpointRemoval`；删除 `forget(terminating: Bool)`，实现 `forget(_ mode: TerminalForgetMode)`（目标变化返回 `.targetChanged`、零 `transport.close()`、零删档）；`CloseSettlementBox` 绑定关闭目标以兼容并发 `detach()` 合并；`beginForget` 移除 `entry.attached &&`，改为在 `authority.lock` 下直接校验 `authority.liveLocked(access.login) && authority.slots[self.id]?.file == nil`（修复追加 1） |

### SSHMonCoreTests 测试文件（新建 1 个，迁移/更新 12 个）

| 文件 | 行数 | 改动摘要 |
| --- | ---: | --- |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalConfirmTargetTests.swift` | 498 | 新建 6 组确定性测试，覆盖：旁观者及 `.controlChanged` 前取 `currentAttachmentIdentity`、`writeTarget.identity` 一致性、角色切换与同附着重连、匹配目标正常结束、已发布与未发布 `.shellReplaced` 返回 `.targetChanged` 且零关闭零删档、PTY 替换/同名同代次重附着/跨会话/已结束/并发不匹配拒绝、追加 1（已登录新建会话首次附着前失败与连接中忘记成功 + P01 已占槽位护栏）、追加 2（`deliver(.paste…)` 跟随开/关/被拒/备用屏与 `.text`/`.bytes` 不跟随） |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1bTests.swift` | 489 | `testR8TargetEncodingAndFeedback` 调整断言：`.text`/`.bytes`/被拒 `.paste` 后 `follows == 0`，被接受的交互 `.paste` 在默认开启跟随时 `follows == 1` |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointLifecycleTests.swift` | 463 | 全部迁移至 `forget(.historyOnly)` / `forget(.terminating(expecting:))`；未附着 `.historyOnly` 校验 `currentAttachmentIdentity == nil` 与 `.targetChanged` |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalDeferredAttachTests.swift` | 498 | 同上迁移；未附着 `.deferredAttach` 校验 `currentAttachmentIdentity == nil` 及外部身份返回 `.targetChanged` 且保留延迟启动许可 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionDeferredAndIdentityTests.swift` | 400 | 迁移损坏存档回退延迟附着用例至 `forget(.terminating(expecting:))` 并校验 `currentAttachmentIdentity == nil` |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalUnboundSessionForgetTests.swift` | 132 | 迁移未登录直连与登录 guest 会话的忘记/终止用例 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointReworkGroupBTests.swift` | 428 | 迁移 B7 自然退出、`.io` 失败后终止、未知宿主 `.historyOnly` 用例 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/{TerminalCheckpointClosureGroupATests,TerminalCheckpointReworkGroupATests,TerminalCheckpointReworkGroupCTests,TerminalColdRestoreTests,TerminalPre0506InterfaceTests,TerminalCheckpointFenceFixTests}.swift` | ≤ 465 | 迁移历史忘记调用点 `forget(terminating: false)` → `forget(.historyOnly)` |
| `docs/refactor/phase-2-evidence/p2-confirm-target.md` | — | 本交付报告 |

---

## 2. 新增与删除符号及零命中验证

### 新增公开符号（SSHMonCore）
- `TerminalAttachmentIdentity`（值类型：`sessionID: UUID`、`attachmentID: String`、`generation: UInt64`）
- `TerminalWriteTarget.identity: TerminalAttachmentIdentity`
- `TerminalSessionCore.currentAttachmentIdentity: TerminalAttachmentIdentity?`
- `TerminalForgetMode`（`.historyOnly`、`.terminating(expecting: TerminalAttachmentIdentity)`）
- `TerminalForgetOutcome.targetChanged`
- `TerminalSessionCore.forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome`

### 删除符号
- `TerminalSessionCore.forget(terminating: Bool) async -> TerminalForgetOutcome`

### 零命中验证命令与输出
> 注：本环境沙盒无 `rg` 可执行文件，使用系统等价 `grep -rn` 扫描 `Packages/SSHMonKit`：

```sh
timeout 1200 grep -rn "forget(terminating:" Packages/SSHMonKit || echo "ZERO_HITS"
# 输出：ZERO_HITS（0 命中）
```

---

## 3. RED / GREEN 验证命令与结果摘要

### 3.1 RED（先于生产改动执行，确认全部反例失败）

1. **运行期 RED（追加 1 & 追加 2，未改任何生产文件）**：
   ```sh
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   timeout 1200 swift test --disable-sandbox --package-path Packages/SSHMonKit \
     --scratch-path /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-sshmonkit \
     --filter TerminalConfirmTargetTests
   ```
   - 退出码：`1`（2 tests executed, 7 failures）
   - 失败摘要：
     - `testDeliverPasteFollowsScrollToBottomOnInputSetting`：`XCTAssertFalse failed - deliver(.paste) must scroll to bottom when scrollToBottomOnInput is enabled`；`XCTAssertEqual failed: ("0") is not equal to ("1")`
     - `testLoggedInNewSessionFailedBeforeFirstAttachForgetsSuccessfully`：`XCTAssertEqual failed: ("removalFailed(hostExitConfirmed: false)") is not equal to ("forgotten")`（首次附着前连接失败与连接中忘记均复现永久 `.removalFailed`；P01 占槽护栏通过）

2. **编译期 RED（Part 1 完整用例加入后，未改任何生产文件）**：
   - 同上命令，退出码：`1`
   - 失败摘要：`TerminalConfirmTargetTests.swift` 报 `value of type 'TerminalSessionCore' has no member 'currentAttachmentIdentity'`、`value of type 'TerminalWriteTarget' has no member 'identity'` 等编译错误。

### 3.2 GREEN（实现与迁移完成后验证）

1. **定向回归：`TerminalConfirmTargetTests`**：
   - 退出码：`0`（**PASS**）：`Executed 6 tests, with 0 failures (0 unexpected) in 0.108 (0.109) seconds`。

2. **中途中发现并结构性修复的回归**：
   - 首次全量运行中 `TerminalCheckpointLifecycleTests.testForgetUsesImmutableCloseOutcomeAcrossConcurrentRequests` 暴露一处并发交错：`close()` 已在当前附着上建立 `activeCloseBox`，并发 `detach()` 抢先将 `isDetaching` 置 `true` 后，后到的 `forget(.terminating(expecting: target))` 误判为 `.targetChanged`。
   - 结构性修法：在 `CloseSettlementBox` 构造时记录其关闭的 `AttachmentIdentityStamp`；`matchesCurrentAttachment` 在 `activeCloseBox != nil && isDetaching` 时双重核验 `activeCloseBox.target == expected.stamp` 与 `inputGate` 的 `currentAttachmentStamp == expected.stamp`（保证同附着并发 `detach()` 可安全合并，而换壳/重附着/错误目标仍严格返回 `.targetChanged`）。

3. **全部 Terminal 测试（`--filter Terminal`）**：
   ```sh
   PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
   GOPATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gopath \
   GOMODCACHE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gopath/pkg/mod \
   GOCACHE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gocache \
   GOFLAGS=-mod=readonly \
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   timeout 1200 swift test --disable-sandbox --package-path Packages/SSHMonKit \
     --scratch-path /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-sshmonkit \
     --filter Terminal
   ```
   - 退出码：`0`（**PASS**）：`SSHMonSSHMacTests` 2/2 passed；`SSHMonCoreTests` 496 executed, 1 skipped, 0 failures (28.547s)。

4. **全量 `SSHMonKit` `swift test`（全部 5 个测试 target）**：
   ```sh
   PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
   GOPATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gopath \
   GOMODCACHE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gopath/pkg/mod \
   GOCACHE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gocache \
   GOFLAGS=-mod=readonly \
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   timeout 1200 swift test --disable-sandbox --package-path Packages/SSHMonKit \
     --scratch-path /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-sshmonkit
   ```
   - 退出码：`0`（**PASS**，合计 **1,162 executed, 2 skipped, 0 failures**）：
     - `SSHMonTestSupportTests.xctest`：3 executed, 0 failures (0.017s)
     - `SSHMonSharedTests.xctest`：31 executed, 0 failures (0.016s)
     - `SSHMonSSHMacTests.xctest`：89 executed, 1 skipped, 0 failures (8.678s)
     - `SSHMonPersistenceTests.xctest`：30 executed, 0 failures (0.822s)
     - `SSHMonCoreTests.xctest`：1,009 executed, 1 skipped, 0 failures (77.305s)

5. **零假按钮 / 未接线 Hook 检查**：
   ```sh
   timeout 1200 bash scripts/check-unwired-hooks.sh
   # PASS: All non-allowlisted optional hooks are wired (142 scanned, 126 wired, 16 allowlisted across 723 files).
   ```

---

## 4. 自查：`AGY-CODE-RULES.md` 第 2 节逐条零命中确认

对全部 8 个修改的 `SSHMonCore` 生产文件及新建测试文件执行模式扫描与人工逐行复核：

```sh
timeout 1200 grep -rnE "objc_setAssociatedObject|XCODE_RUNNING_FOR_PREVIEWS|isTesting|Task\.yield|sleep\(|\btry\?|catch[[:space:]]*\{[[:space:]]*\}|didSet|reconcile|localReservation|isMutating|isDispatching" \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointTypes.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTypes.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDelivery.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputs.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionWriteQueue.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCore.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionLifecycle.swift \
  Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalConfirmTargetTests.swift || echo "ZERO_PATCH_HITS"
# 输出：ZERO_PATCH_HITS
```

逐条核对结论：
1. **绕过所有权**（关联对象、单例/全局注册表、扩展偷挂状态、反射、swizzle）：**无命中**。所有附着代次归 `TerminalSessionInputGate`，生命周期归 `TerminalSessionCore` / `TerminalSessionLifecycle`，存档槽位归 `TerminalCheckpointAuthority`。
2. **豁免与特例**（场景布尔参数、重入标志、预览/测试分支）：**无命中**。相反，删去了旧的 `forget(terminating: Bool)` 布尔入口，未引入任何测试专用分支。
3. **事后对账**（`didSet` + 正在修改标志 + `reconcile`）：**无命中**。`currentAttachmentIdentity` 为纯派生查询；`TerminalWriteTarget` 转发 `identity` 字段，无双份拷贝。
4. **可选依赖 + 回退 / 新旧并存**：**无命中**。旧 `forget(terminating: Bool)` 已完整删除，无过渡桥接或兼容开关；`deliver(.paste…)` 与 `paste(_:)` 共用唯一 `inputFollow()` 与 `enqueueInput` 路径。
5. **吞错**（`try?`、空 `catch`、错误转空结果）：**无命中**。
6. **暂态拼凑**：**无命中**。沿用 `TerminalSessionInputGate` 的「一处捕获 + 一处校验」原子快照模型。
7. **测试补丁**（`Task.yield()` / `sleep` / 放宽断言）：**无命中**。全部新增用例使用 `DemandLatch`、`TestAsyncGate`、`waitUntilParserIdle()` 与 `parserQueue.suspend()` 确定性屏障，断言外部可见行为与结果。

---

## 5. 质询、同模块所有者文件说明与留给后续平台块的事项

### 5.1 同模块 `SSHMonCore/Terminal/` 补充编辑说明（零绕过，严格位于 `SSHMonCore` 内）
任务卡最初点名了 `TerminalSessionLifecycle.swift`、`TerminalSessionTypes.swift`（以及追加 2 允许的 `TerminalSessionDelivery.swift`）。实际读码后确认以下 5 个同目录所有者文件为结构性必改（未改 `App/**` 与其他模块，且与 Wave 1 六路文件集完全零重叠）：
1. `TerminalCheckpointTypes.swift`：`TerminalForgetOutcome` 实际声明在此文件（非 `TerminalSessionTypes.swift`），Swift 无法跨文件向 `enum` 新增 `case targetChanged`。
2. `TerminalSessionInputGate.swift`：`WriteAdmissionSnapshot.current` 为 `fileprivate`，且既有 4 个 `WriteAdmission.Kind` 要么要求 `writable == true`（排除旁观者），要么不校 `generation`（`.resize`）；捕获与校验 `AttachmentIdentityStamp` 只能放在所有者 `TerminalSessionInputGate` 内。
3. `TerminalSessionInputs.swift` & `TerminalSessionWriteQueue.swift`：`inputFollow()` 原为 `private` 且 `writes.commit` 对 `.delivery` 一律返回 `nil` 导致 `enqueueInput` 提前返回，不改这两个所有者就无法让 `deliver(.paste…)` 与 `paste(_:)` 复用同一输入跟随判定。
4. `TerminalSessionCore.swift`：`pendingForget` 与 `failedRemoval` 存储属性声明在此（2 行类型升级，使并发不同目标的 `forget` 互不错误合并，且 `removalFailed` 重试保留目标绑定）。

### 5.2 留给后续平台块 / 集成的编译断点与迁移项（本卡按规定未改 `App/**`）
1. **枚举穷举补齐**：`App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift:144–148` 对 `TerminalForgetOutcome` 做了穷举 `switch`，集成时需补 `case .targetChanged: break`。
2. **协议与调用方迁移**（`06C-B`、`06C-C` 返工 2、`05C-D`、`06C-D`）：
   - `App/macOS/Terminal/Host/MacTerminalHostContracts.swift:429`、`App/iOS/Terminal/MobileTerminalSessionContracts.swift:260, 421` 及其测试替身仍为旧签名 `forget(terminating: Bool)`，集成时统一迁移至 `forget(_ mode: TerminalForgetMode)`（活跃确认弹出时取 `currentAttachmentIdentity`，确认时调用 `.terminating(expecting:)`；历史关闭/忘记历史/重试删除调用 `.historyOnly`）。
3. **关于 `TerminalSessionCore.close()`**：本卡按卡内范围保留 `close()` 签名未改；如平台层仍有「用户确认后仅调用 `close()`（非 `forget`）」的场景，建议在后续评估是否同样收敛到带 `TerminalAttachmentIdentity` 的入口。
4. **未完成项**：无（本卡范围内的实现、迁移、RED/GREEN 与自查全部完成；`App/**` 构建与平台接线归对应平台块/集成验收）。


---

## 6. 复审裁定第 1 条跟进：`close()` 改为 `close(expecting:)`（2026-12-22）

> 对应裁定：`docs/refactor/cards/P2-0506-confirm-target.md`「Claude 对 Codex 审查的裁定」第 1 条（P0 采纳；第 2、3 条按裁定降为 P2 进 BACKLOG，本轮未动；未改 `App/**`，未读 `.git`，未运行 `git`，未执行 `kill`/`pkill`）

### 6.1 设计说明（对照 `AGY-CODE-RULES.md` §0）
- **裁定要求**：删除无参公开入口 `close()`，改为 `close(expecting: TerminalAttachmentIdentity)`；身份不一致时不发关闭帧，返回 `.targetChanged`（返回值可与 forget 共用或新建 close outcome，取最简方案）。
- **采用方案**：直接复用既有公开枚举 `TerminalCloseOutcome` 并新增 `case targetChanged`，将签名改为 `@discardableResult public func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome`；删除无参 `public func close() async`。同时让 `performForget(.terminating(let expected))` 直接调用 `await close(expecting: expected)`，并将 `expected.stamp` 传入 `closeInternal(target:)` 写入 `CloseSettlementBox.target`。
- **为什么更简单统一**：避免新增与 `TerminalCloseOutcome` 重复 3 个 case 的第二个公开关闭结果枚举，也避免借用含 `.forgotten`/`.removalFailed`（且缺 `exitCode`）的 `TerminalForgetOutcome`；`close(expecting:)` 与 `forget(.terminating(expecting:))` 共享单一附着校验入口；身份不匹配时立即返回 `.targetChanged`，零 `transport.close()`、不修改 `lastCloseOutcome`、不发射 `.closeOutcome` 反馈事件。
- **代价**：`TerminalCloseOutcome` 新增 `case targetChanged` 后，若后续平台块对 `TerminalCloseOutcome` 做穷举 `switch` 需补该分支（本仓库 `App/**` 当前无对 `TerminalCloseOutcome` 的穷举 `switch`）；`TerminalCheckpointAuthority.forget(_:outcome:)` 已同步处理 `case .targetChanged: return .finished(.targetChanged)`。

### 6.2 本轮改动文件清单（全部 Swift 文件 ≤ 500 行）

#### SSHMonCore 生产文件（修改 3 个）

| 文件 | 行数 | 改动摘要 |
| --- | ---: | --- |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTypes.swift` | 373 | 为 `TerminalCloseOutcome` 新增 `case targetChanged`，更新注释为 `TerminalSessionCore.close(expecting:)` |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionLifecycle.swift` | 467 | 删除 `public func close() async`；新增 `@discardableResult public func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome`；`performForget(.terminating)` 统一委托给 `close(expecting:)`；`closeInternal(target:)` 使用已校验的 `expected.stamp` 构造 `CloseSettlementBox` |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointLifecycle.swift` | 245 | `TerminalCheckpointAuthority.forget(_:outcome:)` 新增 `case .targetChanged: return .finished(.targetChanged)` |

#### SSHMonCoreTests 测试文件（新建 1 个，迁移/补充 10 个）

| 文件 | 行数 | 改动摘要 |
| --- | ---: | --- |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCloseTargetTests.swift` | 391 | 新建 4 组确定性测试，覆盖：控制器/旁观者匹配身份确认退出（保留存档）、拒绝后重试与不确定退出；已发布与未发布 `.shellReplaced` 返回 `.targetChanged` 且零关闭、零 `lastCloseOutcome`、零 `.closeOutcome` 反馈；同附着名重附着、PTY 替换、跨会话、离线断连与重连恢复、保留既有 `lastCloseOutcome`、已结束会话拒绝；并发匹配合并/不匹配立即拒绝、关闭中换壳隔离与并发 `detach()` 合并 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionCloseAndDetachTests.swift` | 294 | 迁移并发合并/拒绝重试、非零退出/不确定退出至 `close(expecting:)` 并断言返回值；`detach()` 进行中调用 `close(expecting:)` 验证返回 `.targetChanged`、零 `transport.close()` 与 `lastCloseOutcome == nil` |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionRework1Tests.swift` | 500 | `runB3Case` 迁移至 `close(expecting: target)` 并校验两端返回结果与 `lastCloseOutcome` 一致 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1aTests.swift` | 399 | 3 处 `close()` 迁移至 `close(expecting:)` 并断言返回结果 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1bTests.swift` | 489 | `testR8PurgeBeforeBlockedWriterReturns` 迁移为 `core.close(expecting: target.identity)` |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionPreStartTests.swift` | 116 | `testCloseBeforeFirstFrame` 验证启动前 `close(expecting:)` 返回 `.targetChanged` 且零 `transport.close()`，随后 `detach()` 在阻断常规唤醒下仍由最终发布送出前置输入通知 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionConcurrencyTests.swift` | 160 | `testConcurrentOutputStormSearchAndHostClose` 等待附着后调用 `close(expecting: target)` 并断言 `.confirmedHostExit(exitCode: 0)` |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointLifecycleTests.swift` | 467 | 3 处 `close()` 迁移至 `close(expecting:)` 并断言返回值 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalColdRestoreTests.swift` | 475 | 恢复中无附着调用 `close(expecting: foreignID)` 验证返回 `.targetChanged` 与零 `transport.close()`；`detach()`/`forget(.historyOnly)` 保持立即取消恢复 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalDeferredAttachTests.swift` | 499 | 未附着延迟会话 `close(expecting: foreignID)` 断言返回 `.targetChanged` 并保持未结束与零传输调用 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointAuthorityTests.swift` | 314 | `testA22DeniedAndUnknownPreserveEligibility` 增加 `.targetChanged` → `.finished(.targetChanged)` 保持保存资格断言 |

### 6.3 新增与删除符号及零命中验证
- **新增公开符号**：
  - `TerminalCloseOutcome.targetChanged`
  - `TerminalSessionCore.close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome`
- **删除符号**：
  - `TerminalSessionCore.close() async`
- **零命中验证命令与输出**（沙盒无 `rg`，使用等价 `grep -rnE`）：
  ```sh
  timeout 1200 grep -rnE "(core|session|c)\.close\(\)|public func close\(\)" \
    Packages/SSHMonKit/Sources/SSHMonCore/Terminal \
    Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal || echo "ZERO_HITS"
  # 输出：ZERO_HITS（0 命中）
  ```

### 6.4 RED / GREEN 验证命令与结果摘要
1. **编译期 RED（新建 `TerminalCloseTargetTests.swift`，未改生产文件）**：
   ```sh
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   timeout 1200 swift test --disable-sandbox --package-path Packages/SSHMonKit \
     --scratch-path /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-sshmonkit \
     --filter TerminalCloseTargetTests
   ```
   - 退出码：`1`；`TerminalCloseTargetTests.swift` 报 `argument passed to call that takes no arguments` 与 `type 'Equatable' has no member 'confirmedHostExit'` / `'denied'` / `'targetChanged'`。

2. **定向 GREEN（`--filter TerminalCloseTargetTests`）**：
   - 同上命令，退出码：`0`（**PASS**）：`Executed 4 tests, with 0 failures (0 unexpected) in 0.052 (0.053) seconds`。

3. **全量 `SSHMonKit` `swift test`（全部 5 个测试 target）**：
   ```sh
   PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
   GOPATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gopath \
   GOMODCACHE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gopath/pkg/mod \
   GOCACHE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/gocache \
   GOFLAGS=-mod=readonly \
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-module-cache \
   timeout 1200 swift test --disable-sandbox --package-path Packages/SSHMonKit \
     --scratch-path /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/spm-sshmonkit
   ```
   - 退出码：`0`（**PASS**，合计 **1,166 executed, 2 skipped, 0 failures**）：
     - `SSHMonTestSupportTests.xctest`：3 executed, 0 failures (0.015s)
     - `SSHMonSharedTests.xctest`：31 executed, 0 failures (0.017s)
     - `SSHMonSSHMacTests.xctest`：89 executed, 1 skipped, 0 failures (3.487s)
     - `SSHMonPersistenceTests.xctest`：30 executed, 0 failures (0.635s)
     - `SSHMonCoreTests.xctest`：1,013 executed, 1 skipped, 0 failures (76.782s)

4. **零假按钮 / 未接线 Hook 检查**：
   ```sh
   timeout 1200 bash scripts/check-unwired-hooks.sh
   # PASS: All non-allowlisted optional hooks are wired (142 scanned, 126 wired, 16 allowlisted across 723 files).
   ```

### 6.5 自查：`AGY-CODE-RULES.md` 第 2 节逐条零命中确认
```sh
timeout 1200 grep -rnE "objc_setAssociatedObject|XCODE_RUNNING_FOR_PREVIEWS|isTesting|Task\.yield|sleep\(|\btry\?|catch[[:space:]]*\{[[:space:]]*\}|didSet|reconcile|localReservation|isMutating|isDispatching" \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTypes.swift \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionLifecycle.swift \
  Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCloseTargetTests.swift || echo "ZERO_PATCH_HITS"
# 输出：ZERO_PATCH_HITS
```
（注：`TerminalCheckpointLifecycle.swift:164` 仅有既有未改动的磁盘重扫方法名 `reconcile(_:verified:)`，本轮仅在 line 69 新增 1 行 `case .targetChanged`。）
- 绕过所有权 / 豁免与特例 / 事后对账 / 可选依赖与新旧并存 / 吞错 / 暂态拼凑 / 测试补丁：**全部无命中**（无参 `close()` 已彻底删除无兼容桥；新增测试全部使用 `DemandLatch`、`TestAsyncGate` 与 `parserQueue.suspend()` 确定性屏障）。

### 6.6 留给后续平台块（05C-D / 06C-D）跟进项（本轮未改 `App/**`）
- `App/macOS/Terminal/Host/MacTerminalHostContracts.swift:421–422`、`App/iOS/Terminal/MobileTerminalSessionContracts.swift:255–256` 及对应测试替身（`MacTerminalHostContractsTests.swift:212, 449`、`MobileIOSFeatureVerificationSuite+SessionContractTests.swift:139`）需同步将 `close()` 契约更新为 `close(expecting: TerminalAttachmentIdentity) async -> TerminalCloseOutcome`。
- `App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:254` 的 `await core.close()` 需迁移为捕获 `currentAttachmentIdentity` 后调用 `close(expecting:)`。
- **未完成项**：无。


---

## 7. 契约跟进：同步更新 macOS / iOS 平台契约与测试替身（2026-12-22）

> 对应任务节：`docs/refactor/cards/P2-0506-confirm-target.md`「契约跟进」
> 遵循规则：`docs/refactor/cards/AGY-CODE-RULES.md`（仅修改「契约跟进」列出的 4 个白名单文件，未改动白名单外任何文件；未读 `.git`，未运行 `git`，未执行 `kill`/`pkill`）

### 7.1 改动文件清单（全部 Swift 文件 ≤ 500 行）

| 文件 | 行数 | 改动摘要 |
| --- | ---: | --- |
| `App/macOS/Terminal/Host/MacTerminalHostContracts.swift` | 462 | `MacTerminalSessionDriver` 新增 `var currentAttachmentIdentity: TerminalAttachmentIdentity? { get }`；`close()` 改为 `@discardableResult func close(expecting expected: TerminalAttachmentIdentity) async -> TerminalCloseOutcome`；`forget(terminating: Bool)` 改为 `@discardableResult func forget(_ mode: TerminalForgetMode) async -> TerminalForgetOutcome`；同步更新 `lastCloseOutcome` / `close(expecting:)` / `forget(_:)` 文档注释 |
| `App/iOS/Terminal/MobileTerminalSessionContracts.swift` | 441 | `MobileTerminalSessionDriving` 执行相同三处改动（新增 `currentAttachmentIdentity`、`close(expecting:) -> TerminalCloseOutcome`、`forget(_ mode: TerminalForgetMode)`）；同步更新 `MobileTerminalRemovalRetryState`、`pendingRemovalRetry`、`close(expecting:)`、`forget(_:)` 及 `MobileTerminalRecoveryControlling` 中引用已删 Core 签名的文档注释（保留 `MobileTerminalRecoveryControlling.forgetSession(id:terminating:)` 签名不动，见 §7.5） |
| `App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift` | 474 | 保持空实现 `extension TerminalSessionCore: @retroactive MacTerminalSessionDriver {}`；对真实 `TerminalSessionCore` 增补 `currentAttachmentIdentity == target.identity` 断言；更新 `StubMacTerminalSessionDriver` 与契约测试覆盖 `currentAttachmentIdentity`、`close(expecting:)`、`forget(.historyOnly)` 与 `forget(.terminating(expecting:))` |
| `App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift` | 494 | 更新 `FakeMobileTerminalSessionDriver` 实现 `currentAttachmentIdentity`、`close(expecting:) -> TerminalCloseOutcome` 与 `forget(_ mode: TerminalForgetMode)`（补全 `case .targetChanged`）；在 `runSessionContractChecks` 新增纯 `import SSHMonCore`（无 `@testable`）跨模块可见性编译证明及 `.removalFailed` / `.targetChanged` / `.forgotten` 行为检查 |

### 7.2 变更 / 删除的契约符号与零命中验证
- **新增契约成员**：
  - `MacTerminalSessionDriver.currentAttachmentIdentity: TerminalAttachmentIdentity?`
  - `MacTerminalSessionDriver.close(expecting:) async -> TerminalCloseOutcome`
  - `MacTerminalSessionDriver.forget(_:) async -> TerminalForgetOutcome`
  - `MobileTerminalSessionDriving.currentAttachmentIdentity: TerminalAttachmentIdentity?`
  - `MobileTerminalSessionDriving.close(expecting:) async -> TerminalCloseOutcome`
  - `MobileTerminalSessionDriving.forget(_:) async -> TerminalForgetOutcome`
- **删除契约成员**：
  - `MacTerminalSessionDriver.close() async`、`MacTerminalSessionDriver.forget(terminating: Bool) async -> TerminalForgetOutcome`
  - `MobileTerminalSessionDriving.close() async`、`MobileTerminalSessionDriving.forget(terminating: Bool) async -> TerminalForgetOutcome`
- **零命中验证**（沙盒无 `rg`，使用等价 `grep -rnE`）：
  ```sh
  timeout 1200 grep -rnE "forget\(terminating:|func close\(\)|TerminalSessionCore\.close\(\)" \
    App/macOS/Terminal/Host/MacTerminalHostContracts.swift \
    App/iOS/Terminal/MobileTerminalSessionContracts.swift \
    App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift \
    App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift || echo "ZERO_HITS"
  # 输出：ZERO_HITS（0 命中）
  ```

### 7.3 RED / GREEN 验证命令与结果摘要

#### RED（改动上述 4 个文件之前）
1. **iOS 构建**：
   ```sh
   timeout 1200 bash scripts/build-ios.sh
   ```
   - 退出码：`65`（**FAIL**）
   - 失败摘要：`App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift:144:13: error: switch must be exhaustive`（缺少 `TerminalForgetOutcome.targetChanged`）。

2. **macOS `MacTerminalHostContractsTests`**：
   ```sh
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-module-cache \
   CFFIXED_USER_HOME=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-user \
   SSHMON_SKIP_PREACTION_SYNC=1 \
   timeout 1200 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
     -destination 'platform=macOS' \
     -derivedDataPath /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData \
     -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeSourcePackages \
     -packageCachePath /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-package-cache \
     -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
     CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 \
     CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-module-cache \
     -only-testing:SSHMonAppTests/MacTerminalHostContractsTests test
   ```
   - 退出码：`65`（**FAIL**）
   - 失败摘要：`App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift:11:1: error: type 'TerminalSessionCore' does not conform to protocol 'MacTerminalSessionDriver'`（缺少旧 `close()` 与 `forget(terminating:)`）。

#### GREEN（完成 4 个白名单文件改动后）
1. **iOS 构建（`scripts/build-ios.sh`）**：
   ```sh
   timeout 1200 bash scripts/build-ios.sh
   ```
   - 退出码：`0`（**PASS**）：`** BUILD SUCCEEDED **`（产物：`.build/IOSDerivedData/Build/Products`）。

2. **零假按钮 / 未接线 Hook 检查**：
   ```sh
   timeout 1200 bash scripts/check-unwired-hooks.sh
   ```
   - 退出码：`0`（**PASS**）：`PASS: All non-allowlisted optional hooks are wired (142 scanned, 126 wired, 16 allowlisted across 723 files).`

3. **macOS `MacTerminalHostContractsTests`（部分通过 / 受白名单外文件阻断运行）**：
   - 上述 `xcodebuild ... -only-testing:SSHMonAppTests/MacTerminalHostContractsTests test` 执行结果：
     - `SSHMonApp` target（含更新后的 `MacTerminalHostContracts.swift`）编译链接通过，0 错误；
     - `SSHMonAppTests` target 在编译白名单外文件 `App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:254:26` 时失败中止（退出码 `65`）：`error: missing argument for parameter 'expecting' in call`（该行仍调用已删除的 `await core.close()`），导致测试 bundle 无法链接运行。
   - 使用与 Xcode 一致的显式模块映射对 `MacTerminalHostContractsTests.swift` 执行前端类型检查：
     ```sh
     timeout 1200 /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend \
       -frontend -typecheck \
       -primary-file /Users/y/data/ios/sshmon-wt/p2-confirm-target/App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift \
       /Users/y/data/ios/sshmon-wt/p2-confirm-target/App/Tests/SSHMonAppTests/AirTTYTerminalTestSupport.swift \
       /Users/y/data/ios/sshmon-wt/p2-confirm-target/App/Tests/SSHMonAppTests/TestSupport/SSHTerminalTestCase.swift \
       -target arm64-apple-macos15.0 -clang-target arm64-apple-macos27.2 -target-sdk-version 27.2 -target-sdk-name macosx27.2 \
       -sdk /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX27.2.sdk \
       -I /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData/Build/Products/Debug \
       -I /Users/y/data/ios/sshmon-wt/p2-confirm-target/Config/CBridge/SSHMonMobileCore \
       -Isystem /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib \
       -F /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData/Build/Products/Debug/PackageFrameworks \
       -F /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData/Build/Products/Debug \
       -F /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Frameworks \
       -module-cache-path /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules \
       -enable-testing -swift-version 6 -D DEBUG -disable-sandbox -module-name SSHMonAppTests \
       -explicit-swift-module-map-file /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData/Build/Intermediates.noindex/SSHMon.build/Debug/SSHMonAppTests.build/Objects-normal/arm64/SSHMonAppTests-dependencies-1.json \
       -disable-implicit-swift-modules -Xcc -fno-implicit-modules -Xcc -fno-implicit-module-maps \
       -load-resolved-plugin '/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libObservationMacros.dylib#/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/bin/swift-plugin-server#ObservationMacros' \
       -load-resolved-plugin '/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libSwiftMacros.dylib#/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/bin/swift-plugin-server#SwiftMacros' \
       && echo "TYPECHECK_PASS"
     ```
     - 退出码：`0`（`TYPECHECK_PASS`），证实空实现 `extension TerminalSessionCore: @retroactive MacTerminalSessionDriver {}` 与 `MacTerminalHostContractsTests.swift` 全部新断言编译无误。

### 7.4 自查：`AGY-CODE-RULES.md` 第 2 节逐条零命中确认
```sh
timeout 1200 grep -rnE "objc_setAssociatedObject|XCODE_RUNNING_FOR_PREVIEWS|isTesting|Task\.yield|sleep\(|\btry\?|catch[[:space:]]*\{[[:space:]]*\}|didSet|reconcile|localReservation|isMutating|isDispatching" \
  App/macOS/Terminal/Host/MacTerminalHostContracts.swift \
  App/iOS/Terminal/MobileTerminalSessionContracts.swift \
  App/Tests/SSHMonAppTests/MacTerminalHostContractsTests.swift \
  App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift || echo "ZERO_PATCH_HITS"
# 输出：ZERO_PATCH_HITS
```
- 绕过所有权 / 豁免与特例 / 事后对账 / 可选依赖与新旧并存 / 吞错 / 暂态拼凑 / 测试补丁：**全部无命中**（旧 `close()` 与 `forget(terminating:)` 契约入口已完整删除，无过渡桥接或兼容重载）。

### 7.5 质询与未完成项（遵循 `AGY-CODE-RULES.md` §1）
1. **质询（阻断 `SSHMonAppTests` 链接与运行 `MacTerminalHostContractsTests`）**：
   - **需改白名单外文件**：`App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:254`。
   - **原因**：`SSHMonAppTests` 使用同步文件夹组（`PBXFileSystemSynchronizedRootGroup`），整个测试 target 一起编译；第 254 行仍存在 `await core.close()`（经全量扫描，`App/` 下仅此一处残留旧 Core `close()` 调用），导致 `xcodebuild ... -only-testing:SSHMonAppTests/MacTerminalHostContractsTests test` 在编译阶段失败、无法链接运行 `MacTerminalHostContractsTests`。按「只改该节列出的契约文件和测试替身」与 §1 规则未擅自修改该文件，请 Claude 裁定是否放开修改该文件（改为捕获 `let closeTarget = try XCTUnwrap(core.currentAttachmentIdentity)` 后调用 `await core.close(expecting: closeTarget)`）再补跑 `MacTerminalHostContractsTests`。
2. **质询（iOS 恢复边界确认）**：
   - **文件**：`App/iOS/Terminal/MobileTerminalSessionContracts.swift:426`（`MobileTerminalRecoveryControlling.forgetSession(id: UUID, terminating: Bool)`）及 `App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift:269`。
   - **说明**：本轮严格按「同样的三处改动」仅修改 `MobileTerminalSessionDriving` 协议签名并同步更新 `MobileTerminalRecoveryControlling` 文档注释，未改动 `forgetSession(id:terminating:)` 的方法签名。若 `06C-C` / `06C-D` 需要经由 `MobileTerminalRecoveryControlling` 透传确认时的 `TerminalAttachmentIdentity`，建议由 Claude 决定是否将该签名同步改为 `forgetSession(id: UUID, mode: TerminalForgetMode)`。
3. **未完成项**：
   - 验证项 1（`MacTerminalHostContractsTests` 运行通过）：`SSHMonApp` 编译与 `MacTerminalHostContractsTests.swift`（含空 `extension TerminalSessionCore: @retroactive MacTerminalSessionDriver {}`）类型检查已通过，但受上述白名单外 `DemoTerminalPTYTransportTests.swift:254` 阻断，尚未完成 `SSHMonAppTests` 链接与执行；验证项 2（`scripts/build-ios.sh`）与验证项 3（`scripts/check-unwired-hooks.sh`）均已 **PASS**。


---

## 8. Codex 复审 P1 修复：迁移 `DemoTerminalPTYTransportTests` 并通过 macOS 定向测试（2026-12-22）

> 对应问题：Codex 复审 P1（`App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift:254` 仍调用已删除的无参 `core.close()`，导致 `SSHMonAppTests` 编译失败，对应 §7.5 第 1 条质询）
> 遵循规则：`docs/refactor/cards/AGY-CODE-RULES.md`（仅改动该测试文件，未改动生产代码中的旧连接驱动调用，未读 `.git`，未运行 `git`，未执行 `kill`/`pkill`）

### 8.1 改动文件清单（全部 Swift 文件 ≤ 500 行）

| 文件 | 行数 | 改动摘要 |
| --- | ---: | --- |
| `App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift` | 259 | 第 254 行 `await core.close()` 改为 `let outcome = await core.close(expecting: target.identity)`，并新增断言 `XCTAssertEqual(outcome, .confirmedHostExit(exitCode: 0))`（保留既有 `core.lastCloseOutcome` 与 `core.state.link` 断言） |

### 8.2 `App/` 全量 `.swift` 扫描验证（零残留 `TerminalSessionCore` 旧调用）

```sh
timeout 1200 grep -rn --include='*.swift' -E '\.close\(\)|forget\(terminating:' App/ || true
timeout 1200 grep -rn --include='*.swift' -E 'TerminalSessionCore|MacTerminalSessionDriver|MobileTerminalSessionDriving|forget\(terminating:' App/ || true
timeout 1200 grep -rn --include='*.swift' -E '\bforget\(' App/ || true
```

- `forget(terminating:` 在 `App/` 下全部 `.swift` 文件中 **0 命中**。
- `App/Tests` 与 `App/iOS/Testing` 中无其他对 `TerminalSessionCore` 无参 `close()` 或 `forget(terminating:)` 的调用（`DemoTerminalPTYTransportTests.swift:168` 为 `TerminalPTYTransport` 的 `transport.close()`，其余 `.close()` 命中均为 `NSWindow`/文件句柄/Socket/SFTP/netd 句柄）。
- 生产代码中的旧连接驱动调用（`App/macOS/Terminal/Session/TerminalConnectionDriver.swift`、`App/macOS/Terminal/Session/SSHTerminalSession+Connection.swift`、`App/iOS/MobileTerminalSessionController.swift`）保持未动，留给 `05C-D` 删除。

### 8.3 macOS 定向 `xcodebuild test` 结果（GREEN）

前置配置同步（`scripts/test-all.sh` 同款 Direct 轨道）：
```sh
timeout 1200 env SSHMON_MAS_BUILD=NO python3 scripts/sync-signing-config.py
```

定向测试命令（参考 `scripts/test-all.sh` 中 `step_macos_app` 写法，追加 `-only-testing`）：
```sh
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-module-cache \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-user \
SSHMON_SKIP_PREACTION_SYNC=1 \
timeout 1200 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=NO SSHMON_SKIP_PREACTION_SYNC=1 \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon-wt/p2-confirm-target/.build/xcode-module-cache \
  -only-testing:SSHMonAppTests/DemoTerminalPTYTransportTests \
  -only-testing:SSHMonAppTests/MacTerminalHostContractsTests \
  test
```

- **结论**：退出码 `0`，`** TEST SUCCEEDED **`（总耗时 18s，合计 **5 executed, 0 failures** in 0.247s）。
- **逐类明细**：
  - `DemoTerminalPTYTransportTests`：**4 executed, 0 failures** (0.156s)
    - `testDemoTransportEmitsCanonicalEventSequenceAndEchoesWithContiguousOffsets`：passed (0.002s)
    - `testDemoTransportLargeEchoChunksWithin64KiBBudgetWithContiguousOffsets`：passed (0.004s)
    - `testDemoTransportRestoreIntentEndsWithSessionNotFound`：passed (0.001s)
    - `testDemoTransportRunsEndToEndThroughTerminalSessionCoreWithoutCheckpoints`：passed (0.149s)
  - `MacTerminalHostContractsTests`：**1 executed, 0 failures** (0.091s)
    - `testHostContractProtocolsAndCoreSubsetConformance`：passed (0.091s)
- **xcresult 路径**：`.build/XcodeDerivedData/Logs/Test/Test-SSHMon-2026.12.22_21-40-26-+0800.xcresult`
- **§7.5 阻断解除**：`SSHMonAppTests` 已完整编译链接并运行通过 `DemoTerminalPTYTransportTests` 与 `MacTerminalHostContractsTests`。

### 8.4 自查与未完成项
- `AGY-CODE-RULES.md` 第 2 节扫描：
  ```sh
  timeout 1200 grep -rnE "objc_setAssociatedObject|XCODE_RUNNING_FOR_PREVIEWS|isTesting|Task\.yield|sleep\(|\btry\?|catch[[:space:]]*\{[[:space:]]*\}|didSet|reconcile|localReservation|isMutating|isDispatching" \
    App/Tests/SSHMonAppTests/DemoTerminalPTYTransportTests.swift || echo "ZERO_PATCH_HITS"
  # 输出：ZERO_PATCH_HITS
  ```
- **未完成项**：无。
