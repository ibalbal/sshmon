# B1 回归 · 旧平台控制器指定会话投递被准入拒绝修复报告

> 对应任务卡：`docs/refactor/dispatch/P2-B1-legacy-delivery-fix-agy.md`
> 遵循规则：`docs/refactor/cards/AGY-CODE-RULES.md`
> 工作区：`/Users/y/data/ios/sshmon`（未读取 `.git`，未执行 `git`，未执行 `kill`/`pkill`）

## 0. 根因定位（精确文件与行号）

**结论：B1 准入本身语义完全正确；根因在旧平台控制器（iOS `MobileTerminalSessionController` 与 macOS `TerminalConnectionDriver`）在初始 `.controlChanged` 到达前就提前发布了 `.connected` 状态，导致 `gate.captureParsed` 以 `.notWritable` 拒绝；此外 iOS 旧控制器还丢弃了 `.replayEnded` / `.controlDenied` / `.reconnecting` / `.reconnected` 事件，且 macOS `WorkbenchReviewPaste` 绕开了 `.currentAttachment` 指定会话路径。**

1. **`SSHMonCore` 准入与传输层契约（无缺陷，未改生产代码）**：
   - `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift:273–279`：每次附着按 P2-00 §2 Clause 3 顺序先入队 `.attached(info)`，再入队 `.controlChanged(handshake.initialControl)`；传输层交接屏障仅在消费 `.controlChanged` 时释放（`notifyHandoffDelivered`）。
   - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionInputGate.swift:38–55, 110–131`：B1（`1e7058d`）要求 `.attached(info)` 将 `writable` 置为 `false`、`role` 置为 `nil`，直到 `.controlChanged(control)`（且 `control.canWrite == true`）才置 `writable = true`；在此之前 `WriteAdmissionSnapshot.validate(_:)`（`:129`）返回 `.notWritable`，`gate.captureParsed(...)` 返回 `nil`。
   - `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalPTYTransport.swift:27–44`：`TerminalSessionInputAdmission.admit(_:forSessionID:)` 对非空 `sessionID` 使用 `.reply(generation: nil)`，其 `immediateSessionID` 为 `stamp.sessionID`（`TerminalSessionInputGate.swift:89–93`），与 `forSessionID` 一致；被拒并非 `immediateSessionID` 不符，而是 `gate.captureParsed` 因 `writable == false` 返回 `nil`。
2. **iOS 旧控制器根因（`P2-06A A7-Ops` 失败直接原因）**：
   - `App/iOS/MobileTerminalSessionController.swift:249–269, 313–325`（修前）：`eventTask` 按事件逐条 `await MainActor.run` 调用 `render`，在收到 `.attached(info)` 时立即设置 `attachedSessionID = info.sessionID` 并 `setPhase(.connected)`（修前 `:318, :324`），此时紧随其后的初始 `.controlChanged(initialControl)` 尚未出队、未交给 `admission.observe(...)`，且传输层交接屏障尚未释放。
   - `App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift:475–483`：`waitUntilConnected(s1)` 在 `phase` 变为 `.connected` 时立刻返回，随后 `MobileDiffTerminalBridge.deliver` → `s1.writeReviewInput`（`MobileTerminalSessionController.swift:400–402`）调用 `admission.admit(data, forSessionID: attachedSessionID)`，在第二次 `MainActor.run`（`.controlChanged`）到达前命中 `writable == false` 返回 `nil` → `writeReviewInput` 返回 `false` → `Diff delivery mismatch: sent=0 written1=0B written2=0`。实测复现为典型竞态：修前 iPhone 16 连续 4/4 失败，iPad Air 1/4 失败、3/4 偶然通过。
   - 伴随缺口：`App/iOS/MobileTerminalSessionController.swift:256–259`（修前）直接 `break` 丢弃 `.replayEnded` / `.controlDenied` / `.reconnecting` / `.reconnected`，从未交给 `admission.observe`，同时 `observeSession`（修前 `:367–385`）从 `events.session(id)` 旁路修改 `phase`，与 `attachment.events` 形成双主竞态。
3. **macOS 旧控制器与 Diff 投递路径根因**：
   - `App/macOS/Terminal/Session/TerminalConnectionDriver.swift:109–125`（修前）：与 iOS 同源问题，在 `.attached(info)` 上立即赋值 `attached = info` 并调用 `session.applyAttachedConnection(info)`（置 `status = .connected`、`acceptsShellInput = true`、触发 `didConnect?()`），早于下一拍 `.controlChanged(initialControl)` 到达 `admission.observe`；同步于 `didConnect` 发起的写入 100% 被 `admission.admit` 拒绝。
   - `App/macOS/Workbench/WorkbenchReviewPaste.swift:14`（修前）：经 `sendPasteTextDirectly` → `sendSessionBytes` → `SSHShellView.send`（`SSHShellView.swift:460–463`），既会触发 `broadcastInputHandler` 把 Diff 评注广播到其它分屏，又走 `.interactive`（`forSessionID: nil`）而非 `.currentAttachment`（`forSessionID: attached.sessionID`）。

## 1. 改动文件清单

| 文件 | 行数 | 改动摘要 |
| --- | --- | --- |
| `App/iOS/MobileTerminalSessionController.swift` | 475 | 1）`eventTask` 仅对 `.output` 走 coalescer，全部非输出事件（含 `.replayEnded` / `.controlDenied` / `.reconnecting` / `.reconnected`）按序转交 `MainActor.run` → `render` → `admission.observe`；2）`.attached(info)` 立即让 `admission.observe` 推进代次/封禁旧令牌并暂存 `pendingAttachment`，待配对初始 `.controlChanged` 经过 `admission.observe` 后调用 `applyAttached` 发布 `attachedSessionID` 与 `.connected`（`observer` 同样完成连接并保持只读拒绝写入）；3）由 `render(.reconnecting/.reconnected)` 独占 `phase` 断线/恢复迁移，`observeSession` 仅同步 `sessionSnapshot`（消除双主竞态）；`.daemonRestarting` / `forgetAttachment` 清空 `pendingAttachment` |
| `App/macOS/Terminal/Session/TerminalConnectionDriver.swift` | 217 | 同构修复：`.attached(info)` 先交 `admission.observe` 并暂存 `pendingAttached`，待配对初始 `.controlChanged` 经过 `admission.observe` 后再原子安装 `generation` / `attached` 并调用 `session.applyAttachedConnection(info)` 与 `observeState`；`.daemonRestarting` / `forgetAttachment` 清空 `pendingAttached` |
| `App/macOS/Terminal/TerminalView/SSHShellView+KeyboardAndPaste.swift` | 360 | 提取纯编码辅助 `encodedPasteBytes(for:)`，供交互粘贴 `sendPasteTextDirectly` 与指定会话 Diff 投递复用，零重复清洗/括弧粘贴逻辑 |
| `App/macOS/Workbench/WorkbenchReviewPaste.swift` | 19 | 改用 `terminal.encodedPasteBytes(for: safe)` + `terminal.sendBroadcastBytes(bytes[...], scope: .currentAttachment)` + `terminal.requestFocusWhenAttached()`：不触发分屏广播，严格走 `TerminalConnectionDriver` 的 `forSessionID: attached.sessionID` 指定会话准入路径 |
| `App/iOS/Testing/MobileIOSFeatureVerificationSuite+M3ReviewRegressions.swift` | 284 | 在 `reviewDeliveryRegressions` 补全确定性回归：验证 controller 在 `.connected` 触发瞬间即可通过指定投递、exclusive observer 正常 `.connected` 但被准入拒绝、SSHCore `.reconnecting` 期间拒绝投递、`.reconnected` 恢复后投递成功 |
| `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests.swift` | 493 | 新增 `testDiffDeliveryWritesStrictlyToDesignatedTerminalSession`：双会话 + 开启分屏广播时 Diff 仅写入指定会话 `s1`（`s2` 零字节）；`didConnect` 同步投递直接通过准入；exclusive observer 正常连接且只读期被准入拦截、升权后通过 FIFO 输出屏障验证恢复投递 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1aTests.swift` | 394 | 新增 `testTerminalSessionInputAdmissionDesignatedSessionLifecycle`：直接覆盖 `TerminalSessionInputAdmission.admit(_:forSessionID:)` 在 `.attached`、observer、controller、错误 sessionID、`.reconnecting`、`.reconnected`、`.shellReplaced`、`.ended` 下的完整契约 |
| `docs/refactor/phase-2-evidence/p2-b1-legacy-delivery.md` | — | 本交付报告 |

（注：全部改动 Swift 文件均满足 `≤ 500` 行上限；`SSHMonCore` 生产代码零改动，B1 准入未放宽、未绕过。）

## 2. 删除符号 / 旧路径与零命中验证

已删除 `App/iOS/MobileTerminalSessionController.swift` 中：
1. `eventTask` 里丢弃 `.streamGap, .replayEnded, .routeChanged, .controlDenied, .reconnecting, .reconnected` 的 `break // P2-05/06 接入` 分支；
2. `observeSession` 中与 `attachment.events` 竞争修改 `phase` 的重复 `switch snapshot.state.phase`（含 `case .connecting where previous?.state.phase == .connected`）。

本机未安装 `rg`，使用等价 `grep -rnE`（`rg -n` 同等正则结果一致）：

```sh
grep -rnE --exclude-dir=.build "case \.streamGap, \.replayEnded, \.routeChanged,[[:space:]]*$|case \.connecting where previous\?\.state\.phase == \.connected" App/iOS/MobileTerminalSessionController.swift || echo "ZERO_HITS"
# 输出：ZERO_HITS（0 命中）
```

## 3. RED / GREEN 验证命令与结果摘要

### 3.1 RED（修前复现，未改生产代码）

1. **iOS 现有用例 `P2-06A A7-Ops` 复现（修前二进制）**：
   ```sh
   timeout 900 xcrun simctl launch --console 6A387E43-D49B-4E62-8676-5621EBED86DA com.sshmon.ios --run-ios-unit-tests
   timeout 900 xcrun simctl launch --console 7436860F-73B9-43C5-B03E-012154D958DA com.sshmon.ios --run-ios-unit-tests
   ```
   - iPhone 16 连续 4/4 次失败：`[IOS-TEST FAIL] P2-06A A7-Ops ... Diff delivery mismatch: sent=0 written1=0B written2=0`（`PASSED=47 FAILED=1`）。
   - iPad Air 11-inch (M2) 4 次中 1 次失败（`PASSED=47 FAILED=1`，同报错），3 次偶发通过（`PASSED=48 FAILED=0`），确认竞态根因。
2. **macOS 新增测试 RED**：
   ```sh
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
   CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/xcode-user \
   SSHMON_SKIP_PREACTION_SYNC=1 \
   timeout 900 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
     -destination 'platform=macOS' -derivedDataPath /Users/y/data/ios/sshmon/.build/XcodeDerivedData \
     -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
     -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
     -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
     CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=0 SSHMON_SKIP_PREACTION_SYNC=1 \
     CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
     -only-testing:SSHMonAppTests/M3DiffAndSourceControlAppTests/testDiffDeliveryWritesStrictlyToDesignatedTerminalSession test
   ```
   - 结果：退出码 `65`（**RED 确认**），两处确定性失败：
     - `M3DiffAndSourceControlAppTests.swift:195: XCTAssertTrue failed - Diff delivery must not write to non-designated session s2`（分屏广播泄漏 + 未走 `.currentAttachment`）；
     - `AirTTYTestWait.swift:58: Timed out waiting for immediate diff write on didConnect after 3.072284625 seconds`（`TerminalConnectionDriver` 在 `.attached` 提前触发 `didConnect` 时被 B1 准入拒写）。
3. **SSHMonKit `TerminalSessionInputAdmission` 单测（确认 Core 准入本身正确）**：
   ```sh
   EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
   CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/spm-module-cache \
   SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/spm-module-cache \
   timeout 900 swift test --disable-sandbox --package-path Packages/SSHMonKit \
     --scratch-path /Users/y/data/ios/sshmon/.build/spm-sshmonkit --filter TerminalSessionB1aTests
   ```
   - 结果：退出码 `0`，14/14 PASS（含新增 `testTerminalSessionInputAdmissionDesignatedSessionLifecycle`）。

### 3.2 GREEN · iOS 编译与双端模拟器 `--run-ios-unit-tests`

构建 `SSHMonIOS`：
```sh
PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/ios-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/ios-module-cache \
SSHMON_SKIP_PREACTION_SYNC=1 \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/ios-user \
timeout 900 xcodebuild -project SSHMon.xcodeproj -scheme SSHMonIOS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /Users/y/data/ios/sshmon/.build/IOSDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/ios-module-cache \
  SSHMON_SKIP_PREACTION_SYNC=1 'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox' build
# 结果：退出码 0，** BUILD SUCCEEDED **
```

安装与运行（按 `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md` §3）：
```sh
# iPad Air 11-inch (M2)
xcrun simctl install 6A387E43-D49B-4E62-8676-5621EBED86DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 6A387E43-D49B-4E62-8676-5621EBED86DA com.sshmon.ios --run-ios-unit-tests

# iPhone 16
xcrun simctl install 7436860F-73B9-43C5-B03E-012154D958DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 7436860F-73B9-43C5-B03E-012154D958DA com.sshmon.ios --run-ios-unit-tests
```
- `iPad Air 11-inch (M2)`：首轮 `PASSED=48 FAILED=0` + 连续复跑 5/5 均为 `PASSED=48 FAILED=0`（合计 6/6 全绿）。
- `iPhone 16`：首轮 `PASSED=48 FAILED=0` + 连续复跑 5/5 均为 `PASSED=48 FAILED=0`（合计 6/6 全绿）。
- `P2-06A A7-Ops` 与 `M3 review regressions`（含 observer / `.connected` 即时投递 / `.reconnecting` 拦截 / `.reconnected` 恢复）双端全部 PASS。

### 3.3 GREEN · macOS App 相关测试

```sh
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/xcode-user \
SSHMON_SKIP_PREACTION_SYNC=1 \
timeout 900 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /Users/y/data/ios/sshmon/.build/XcodeDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=0 SSHMON_SKIP_PREACTION_SYNC=1 \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
  -only-testing:SSHMonAppTests/AirTTYTerminalConnectionTests \
  -only-testing:SSHMonAppTests/M3DiffAndSourceControlAppTests \
  -only-testing:SSHMonAppTests/M3DiffAndSourceControlSecurityTests \
  -only-testing:SSHMonAppTests/TerminalSplitAndPasteSanitizationTests \
  -only-testing:SSHMonAppTests/TerminalInputLatencyAndCoalescingTests \
  -only-testing:SSHMonAppTests/WorkbenchShellTests test
```
- 结果：退出码 `0`，`** TEST SUCCEEDED **`（**48/48 PASS, 0 failures**）：
  - `AirTTYTerminalConnectionTests`：13/13
  - `M3DiffAndSourceControlAppTests`：6/6（含新增 `testDiffDeliveryWritesStrictlyToDesignatedTerminalSession`）
  - `M3DiffAndSourceControlSecurityTests`：9/9
  - `TerminalInputLatencyAndCoalescingTests`：2/2
  - `TerminalSplitAndPasteSanitizationTests`：8/8
  - `WorkbenchShellTests`：10/10

### 3.4 GREEN · SSHMonKit 全量 `swift test`

```sh
PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
GOPATH=/Users/y/data/ios/sshmon/.build/gopath \
GOMODCACHE=/Users/y/data/ios/sshmon/.build/gopath/pkg/mod \
GOCACHE=/Users/y/data/ios/sshmon/.build/gocache \
GOFLAGS=-mod=readonly \
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/spm-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/spm-module-cache \
timeout 900 swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path /Users/y/data/ios/sshmon/.build/spm-sshmonkit
```
- 结果：退出码 `0`（**PASS**，5 个测试 target 合计 **1,135 executed, 2 skipped, 0 failures**）：
  - `SSHMonTestSupportTests.xctest`：3 tests, 0 failures
  - `SSHMonSharedTests.xctest`：31 tests, 0 failures
  - `SSHMonSSHMacTests.xctest`：89 tests, 1 skipped, 0 failures
  - `SSHMonPersistenceTests.xctest`：30 tests, 0 failures
  - `SSHMonCoreTests.xctest`：982 tests, 1 skipped, 0 failures（B1 全量单测全部通过）

### 3.5 钩子门禁

```sh
timeout 900 bash scripts/check-unwired-hooks.sh
# PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).
```

## 4. `AGY-CODE-RULES §2` 自查（逐条确认无命中）

已对全部 7 个改动文件执行静态扫描：
```sh
grep -rnE 'objc_setAssociatedObject|ObjectiveC|static[[:space:]]+(let|var)|XCODE_RUNNING_FOR_PREVIEWS|isTesting|didSet|reconcile|try\?|catch[[:space:]]*\{[[:space:]]*\}|Task\.yield|Task\.sleep|sleep\(|usleep' \
  App/iOS/MobileTerminalSessionController.swift \
  App/macOS/Terminal/Session/TerminalConnectionDriver.swift \
  App/macOS/Terminal/TerminalView/SSHShellView+KeyboardAndPaste.swift \
  App/macOS/Workbench/WorkbenchReviewPaste.swift \
  App/iOS/Testing/MobileIOSFeatureVerificationSuite+M3ReviewRegressions.swift \
  App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests.swift \
  Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSessionB1aTests.swift
```
仅命中既有未改动行（`MobileTerminalSessionController.swift:284`、`TerminalConnectionDriver.swift:106,215`、不可变常量 `maxOSC52ClipboardBytes` / `samplePatch` 及测试临时目录清理 `defer { try? removeItem }`），本轮新增/修改代码全部零命中：

1. **绕过所有权**：无 `objc_setAssociatedObject` / 全局可变状态 / 扩展偷挂状态 / 反射 / swizzle；准入所有权完全保留在 `SSHMonCore` `TerminalSessionInputAdmission`（`TerminalSessionInputGate`），控制器只补齐事件转交并按协议握手完整边界发布连接状态。
2. **豁免与特例**：无新增布尔开关、重入标志、`XCODE_RUNNING_FOR_PREVIEWS` / `isTesting` 或测试专用生产分支；未在任何调用点跳过准入。
3. **事后对账**：无 `didSet` 或 `reconcile...()`；反而删除了 iOS `observeSession` 对 `phase` 的旁路修改，使 `attachment.events` → `render` 成为 `admission` 与 `phase` 的单一所有者。
4. **可选依赖 + 回退**：无新增可选依赖与回退默认值；无新旧路径并存。
5. **吞错**：本轮新增代码与测试零 `try?`、零空 `catch`。
6. **暂态拼凑**：无多游标拼凑态；`pendingAttachment` / `pendingAttached` 仅对应传输协议 P2-00 §2 Clause 3 的原子两事件附着头（`.attached` + 紧随其后的初始 `.controlChanged`），随 `.controlChanged` 消费或 `.daemonRestarting` / `.ended` / `forgetAttachment` 清除。
7. **测试补丁**：零 `Task.yield()` / `sleep`；测试均用 `didConnect`、`onPhaseOrActivityChanged`、观测追踪与 FIFO 输出屏障（`promoted-fence`）做确定性验证，断言用户可见行为（写入指定 PTY 字节与非指定/只读/断线会话零写入）。

## 5. 质询与未完成项

- **未完成项**：无。
- **说明（macOS 遗留异步回执边界，记录供后续 P2-05C 迁移参考）**：macOS `WorkbenchReviewPaste.deliver` 当前是同步 `-> Bool` 接口，而 `TerminalConnectionDriver.bindInput` 经 `InProcessTerminalCallbacks.sendData: ([UInt8], InputScope) -> Void` 异步投递；当目标为只读 exclusive observer 时，B1 准入已可靠拦截且零字节写入 PTY（本次新增测试已验证），但 `WorkbenchReviewPaste.deliver` 本身仍返回 `true`。该异步确认语义将在 P2-05C 切入 `TerminalSessionCore.deliver(_:to:)` 后由核心统一收敛，本卡不擅自扩大范围修改 `InProcessTerminalCallbacks` 与 `DiffReviewStore` 签名。


---

## 返工 1：macOS 指定投递返回真实结果

> 对应任务卡：`docs/refactor/dispatch/P2-B1-legacy-delivery-fix1-agy.md`
> 遵循规则：`docs/refactor/cards/AGY-CODE-RULES.md`
> 工作区：`/Users/y/data/ios/sshmon`（未读取 `.git`，未执行 `git`，未执行 `kill`/`pkill`）

### R1.1 方案与所有权摘要

与 iOS `MobileTerminalSessionController.writeReviewInput` 完全同构，结果由真实传输所有者给出、零吞错、零可选回退：
1. **`TerminalConnectionDriver`（远端/托管会话所有者）**：在既有 `Input` 枚举与单一 `inputs` FIFO 流新增 `.deliver(TerminalAdmittedInput, sessionID: String, DeliveryContinuation)`；`deliverData` 先校验非空、当前 `attachment`、`attached` 与 `admission.admit(Data(bytes), forSessionID: attached.sessionID)`（拒绝即同步返回 `false`），再按序入队由 `inputTask` 调用 `try await input.submit(to: attachment)`（即 `writeImmediately`），仅在返回 `true` 且会话仍附着于同一 `attachment`/`sessionID` 时恢复 `true`，异常显式在 `catch` 中恢复 `false`（不吞错、不用 `try?`）；单次恢复包装 `DeliveryContinuation` 在 `deinit` 时兜底恢复 `false`，避免流终止或取消时悬挂 continuation。交互路径 `.interactive` `sendData` 保持原样未改动。
2. **`LocalPTYMasterIO` / `LocalPTYSession`（本机 PTY 所有者）**：`PTYMasterDescriptorBox.enqueueWrite(_:)` 改为 `@discardableResult -> Bool`，返回真实写入/入队结果（fd 关闭、写入错误或缓冲溢出返回 `false`）；`LocalPTYSession` 的 `deliverData` 在同一串行 `ioQueue` 上返回该真实结果。
3. **`SSHShellView` 与 `WorkbenchReviewPaste`**：`InProcessTerminalCallbacks` 新增必需成员 `deliverData: @MainActor ([UInt8]) async -> Bool`（非可选、无默认值回退）；`SSHShellView.deliverCurrentAttachmentBytes(_:)` 仅在活跃传输确认投递成功后返回 `true` 并触发滚底/`outgoingDataObserver`/`recordUserInput`，无活跃传输或被拒时 fail-closed 返回 `false` 且零副作用；`WorkbenchReviewPaste.deliver` 改为 `async -> Bool`，仅在 `await terminal.deliverCurrentAttachmentBytes(bytes[...])` 返回 `true` 后才聚焦并返回 `true`。
4. **全部调用方对齐**：`AppModel.sendTextToActiveWorkbenchTerminal`、`AppModel.deliverInstruction`、`OrchestrationWorkbenchStore.onPasteFixToTerminal`、`WorkbenchBotStore.onDeliverInstruction` 全部改为 `async -> Bool` 并 `await` 返回真实投递结果（`DiffReviewStore.sendToTerminal` 与 `SourceControlStore.sendToTerminal` 原即为 `async -> Bool`，现直接 `await`）。

### R1.2 改动文件清单

| 文件 | 行数 | 改动摘要 |
| --- | --- | --- |
| `App/macOS/Terminal/Session/TerminalConnectionDriver.swift` | 270 | 新增 `DeliveryContinuation` 与 `Input.deliver`；在 `InProcessTerminalCallbacks` 接入 `deliverData`，按同一 FIFO 调用 `input.submit(to: attachment)`（`writeImmediately`）并返回真实 `Bool`，拒绝与异常均返回 `false`；交互 `sendData` 保持原样 |
| `App/macOS/Terminal/TerminalView/SSHShellView.swift` | 496 | `InProcessTerminalCallbacks` 新增必需字段 `deliverData: @MainActor ([UInt8]) async -> Bool`；新增 `deliverCurrentAttachmentBytes(_:) async -> Bool`（无传输或被拒返回 `false` 且零副作用） |
| `App/macOS/Workbench/LocalPTYMasterIO.swift` | 313 | `PTYMasterDescriptorBox.enqueueWrite(_:)` 改为 `@discardableResult -> Bool`，反映关闭/错误/缓冲溢出真实结果 |
| `App/macOS/Workbench/LocalPTYSession.swift` | 450 | 在 `InProcessTerminalCallbacks` 接入 `deliverData`，经同一 `ioQueue` 返回 `box.enqueueWrite(bytes)` 真实结果 |
| `App/macOS/Workbench/WorkbenchReviewPaste.swift` | 19 | `deliver(_:to:)` 改为 `async -> Bool`，经 `await terminal.deliverCurrentAttachmentBytes(bytes[...])` 返回真实结果，仅成功时调用 `requestFocusWhenAttached()` |
| `App/macOS/Workbench/WorkbenchM3Wiring.swift` | 319 | `sendTextToActiveWorkbenchTerminal(_:)` 改为 `async -> Bool` 并 `await WorkbenchReviewPaste.deliver`；`workbenchDiffReviewStore` / `workbenchSourceControlStore` / `workbenchOrchestrationStore` 回调全部 `await` 返回真实结果 |
| `App/macOS/Workbench/Orchestration/OrchestrationWorkbenchStore.swift` | 462 | `onPasteFixToTerminal` 签名改为 `(@MainActor (_ command: String) async -> Bool)?` |
| `App/macOS/Workbench/Orchestration/OrchestrationWorkbenchStore+AIOps.swift` | 291 | `confirmAndPastePendingFix` 改为 `await onPasteFixToTerminal?(safeCommand) ?? false` |
| `App/macOS/Workbench/Bots/AppModel+WorkbenchBotIO.swift` | 177 | `deliverInstruction(_:toSessionID:)` 改为 `async -> Bool` 并 `await WorkbenchReviewPaste.deliver` |
| `App/macOS/Workbench/Bots/AppModel+WorkbenchBots.swift` | 349 | `store.onDeliverInstruction` 回调改为 `await self?.deliverInstruction(...) ?? false` |
| `App/macOS/Workbench/Bots/WorkbenchBotStore.swift` | 454 | `onDeliverInstruction` 签名改为 `(@MainActor (UUID, String) async -> Bool)?` |
| `App/Tests/SSHMonAppTests/M3DiffAndSourceControlAppTests.swift` | 494 | 在 `testDiffDeliveryWritesStrictlyToDesignatedTerminalSession` 断言：只读 observer 直接投递与 `DiffReviewStore.sendOpenNotesToAgent()` 均返回 `false`、批注保持 `.open`、写入零字节；`writeImmediately` 抛 `.policyDenied` 异常时返回 `false` 且批注保持 `.open`；升权后投递返回 `true` 且批注转为 `.sentToAgent` |
| `App/Tests/SSHMonAppTests/M3DiffAndSourceControlSecurityTests.swift` | 347 | `testReviewPasteRequiresBracketedModeForMultilineAndFramesExactlyOnce` 改为 `async`，验证无活跃传输与传输返回 `false` 时 fail-closed 返回 `false` 且 `outgoingDataObserver` 零字节，活跃传输返回 `true` 时精确单次 bracketed-paste 封装 |
| `App/Tests/SSHMonAppTests/TerminalCursorAndRenderLifecycleTests.swift` | 274 | 补齐两处测试夹具 `InProcessTerminalCallbacks` 的必需 `deliverData` 参数 |
| `App/Tests/SSHMonAppTests/MacAppStoreSandboxComplianceTests.swift` | 504 | 补齐测试夹具 `InProcessTerminalCallbacks` 的必需 `deliverData` 参数（原文件 503 行，+1 行） |
| `App/Tests/SSHMonAppTests/TerminalSplitTreeMigrationTests.swift` | 1128 | 补齐测试夹具 `InProcessTerminalCallbacks` 的必需 `deliverData` 参数（原文件 1124 行，+4 行） |

（注：全部生产文件及 `M3DiffAndSourceControlAppTests.swift` / `M3DiffAndSourceControlSecurityTests.swift` / `TerminalCursorAndRenderLifecycleTests.swift` 均满足 `≤ 500` 行上限；`MacAppStoreSandboxComplianceTests.swift` 与 `TerminalSplitTreeMigrationTests.swift` 仅补齐必需闭包参数，未增新逻辑。）

### R1.3 删除旧符号 / 旧路径与零命中验证

已移除同步假返回路径：
- `WorkbenchReviewPaste.deliver(_ raw: String, to terminal: SSHShellView) -> Bool`（改为 `async -> Bool`）
- `WorkbenchReviewPaste.swift` 中旧调用 `terminal.sendBroadcastBytes(bytes[...], scope: .currentAttachment)` 与无条件 `return true`

本机未安装 `rg`，使用等价 `grep -rnE`（`rg -n` 同等正则结果一致）：
```sh
grep -rnE 'static func deliver\(_ raw: String, to terminal: SSHShellView\) -> Bool|terminal\.sendBroadcastBytes\(bytes\[\.\.\.\], scope: \.currentAttachment\)' App Packages/SSHMonKit/Sources || echo "ZERO_HITS"
# 输出：ZERO_HITS（0 命中）
```

### R1.4 RED / GREEN 验证命令与结果摘要

#### 1) RED（修前复现，仅修改 `M3DiffAndSourceControlAppTests.swift`）
```sh
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/xcode-user \
SSHMON_SKIP_PREACTION_SYNC=1 \
timeout 900 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /Users/y/data/ios/sshmon/.build/XcodeDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=0 SSHMON_SKIP_PREACTION_SYNC=1 \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
  -only-testing:SSHMonAppTests/M3DiffAndSourceControlAppTests/testDiffDeliveryWritesStrictlyToDesignatedTerminalSession test
```
- 结果：退出码 `65`（**RED 确认**，6 failures），精确复现 Codex P1：
  - `M3DiffAndSourceControlAppTests.swift:241`: `XCTAssertFalse failed - Read-only observer delivery must return false`
  - `M3DiffAndSourceControlAppTests.swift:243`: `XCTAssertFalse failed - DiffReviewStore must report false when observer rejects delivery`
  - `M3DiffAndSourceControlAppTests.swift:244`: `XCTAssertEqual failed: ("Optional(SSHMonCore.DiffCommentStatus.sentToAgent)") is not equal to ("Optional(SSHMonCore.DiffCommentStatus.open)") - Rejected observer comment must remain open`
  - 随后因批注被误标 `.sentToAgent`，导致升权后无待发送批注并触发 `:253`、`:255` 与 `AirTTYTestWait.swift:58` 超时失败。

#### 2) GREEN · macOS 相关测试套件（14 个测试类）
```sh
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/xcode-user \
SSHMON_SKIP_PREACTION_SYNC=1 \
timeout 900 xcodebuild -project SSHMon.xcodeproj -scheme SSHMon -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /Users/y/data/ios/sshmon/.build/XcodeDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES SSHMON_MAS_BUILD=0 SSHMON_SKIP_PREACTION_SYNC=1 \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/xcode-module-cache \
  -only-testing:SSHMonAppTests/AirTTYTerminalConnectionTests \
  -only-testing:SSHMonAppTests/M3DiffAndSourceControlAppTests \
  -only-testing:SSHMonAppTests/M3DiffAndSourceControlSecurityTests \
  -only-testing:SSHMonAppTests/M4OrchestrationAndDesignTests \
  -only-testing:SSHMonAppTests/M4OrchestrationSecurityTests \
  -only-testing:SSHMonAppTests/BotDomainAndPersistenceTests \
  -only-testing:SSHMonAppTests/WorkbenchV31BotConversationTests \
  -only-testing:SSHMonAppTests/WorkbenchBrokerAndLocalPTYTests \
  -only-testing:SSHMonAppTests/TerminalCursorAndRenderLifecycleTests \
  -only-testing:SSHMonAppTests/TerminalSplitAndPasteSanitizationTests \
  -only-testing:SSHMonAppTests/TerminalSplitTreeMigrationTests \
  -only-testing:SSHMonAppTests/TerminalInputLatencyAndCoalescingTests \
  -only-testing:SSHMonAppTests/MacAppStoreSandboxComplianceTests \
  -only-testing:SSHMonAppTests/WorkbenchShellTests test
```
- 结果：退出码 `0`，`** TEST SUCCEEDED **`（**108 executed, 1 skipped, 0 failures**；`testDiffDeliveryWritesStrictlyToDesignatedTerminalSession` 与 `testReviewPasteRequiresBracketedModeForMultilineAndFramesExactlyOnce` 均通过；1 个 skipped 为既有的 `WorkbenchBrokerAndLocalPTYTests.testForkPTYAcquiresControllingTTYDeliversCtrlCSigintAndReapsWithoutZombie`）。

#### 3) GREEN · iOS 构建与双端模拟器 `--run-ios-unit-tests`
```sh
PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/ios-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/ios-module-cache \
SSHMON_SKIP_PREACTION_SYNC=1 \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/ios-user \
timeout 900 xcodebuild -project SSHMon.xcodeproj -scheme SSHMonIOS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /Users/y/data/ios/sshmon/.build/IOSDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/ios-module-cache \
  SSHMON_SKIP_PREACTION_SYNC=1 'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox' build
# 结果：退出码 0，** BUILD SUCCEEDED **

timeout 900 xcrun simctl install 6A387E43-D49B-4E62-8676-5621EBED86DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 6A387E43-D49B-4E62-8676-5621EBED86DA com.sshmon.ios --run-ios-unit-tests
# iPad Air 11-inch (M2)：[IOS-TEST SUMMARY] PASSED=48 FAILED=0

timeout 900 xcrun simctl install 7436860F-73B9-43C5-B03E-012154D958DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 7436860F-73B9-43C5-B03E-012154D958DA com.sshmon.ios --run-ios-unit-tests
# iPhone 16：[IOS-TEST SUMMARY] PASSED=48 FAILED=0
```

#### 4) GREEN · SSHMonKit 全量 `swift test`
```sh
PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
GOPATH=/Users/y/data/ios/sshmon/.build/gopath \
GOMODCACHE=/Users/y/data/ios/sshmon/.build/gopath/pkg/mod \
GOCACHE=/Users/y/data/ios/sshmon/.build/gocache \
GOFLAGS=-mod=readonly \
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/spm-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/spm-module-cache \
timeout 900 swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path /Users/y/data/ios/sshmon/.build/spm-sshmonkit
```
- 结果：退出码 `0`（**PASS**，5 个测试 target 合计 **1,135 executed, 2 skipped, 0 failures**：`SSHMonTestSupportTests` 3/3、`SSHMonSharedTests` 31/31、`SSHMonSSHMacTests` 89 [1 skipped]、`SSHMonPersistenceTests` 30/30、`SSHMonCoreTests` 982 [1 skipped]）。

#### 5) 钩子门禁
```sh
timeout 900 bash scripts/check-unwired-hooks.sh
# PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).
```

### R1.5 `AGY-CODE-RULES §2` 自查（逐条确认无命中）

已对返工 1 涉及的 13 个主要改动文件执行静态扫描（`objc_setAssociatedObject` / `ObjectiveC` / `static let|var` / `XCODE_RUNNING_FOR_PREVIEWS` / `isTesting` / `didSet` / `reconcile` / `try?` / 空 `catch` / `Task.yield` / `Task.sleep` / `sleep(` / `usleep`），仅命中既有未改动行（如 `TerminalConnectionDriver.swift:132,268`、不可变常量与既有 `didSet`/测试清理），返工 1 新增/改动代码全部零命中：
1. **绕过所有权**：无关联对象、全局可变状态、扩展偷挂状态、反射或 swizzle；投递结果完全由传输所有者（`TerminalConnectionDriver` / `LocalPTYSession`）给出。
2. **豁免与特例**：无新增布尔开关、重入标志、预览/测试环境分支或测试特例生产代码。
3. **事后对账**：无新增 `didSet` 或 `reconcile...()`。
4. **可选依赖 + 回退**：`InProcessTerminalCallbacks.deliverData` 为非可选必需成员，无 `?? 默认值` 回退，无新旧路径并存。
5. **吞错**：`.deliver` 分支不使用 `try?`，`catch` 显式调用 `reply.resume(returning: false)` 返回真实失败结果（同时 `AirTTYTerminalAttachment.writeImmediately` 已按契约传播底层写失败）。
6. **暂态拼凑**：无多游标/多标志拼凑态；复用既有单一 `inputs` FIFO 与 `TerminalSessionInputAdmission`。
7. **测试补丁**：零 `Task.yield()` / `sleep`；通过 `didConnect`、`promoted-fence` 输出屏障与 `scriptWriteError` 做确定性行为断言。

### R1.6 质询与未完成项

- **未完成项**：无。
- **质询**：无。
