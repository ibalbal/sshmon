# 接口补充 · `TerminalSplitTree.replaceLeaf` 交付报告

> 对应任务卡：`docs/refactor/cards/P2-SPLIT-replaceLeaf.md`
> 遵循规则：`docs/refactor/cards/AGY-CODE-RULES.md`
> 工作区：`/Users/y/data/ios/sshmon`（未读取 `.git`，未执行 `git`，未运行 `test-all.sh`，未执行 `kill`/`pkill`）

## 1. 改动文件清单

全部改动严格限于任务卡白名单（及本交付报告）：

| 文件 | 行数 | 改动摘要 |
| --- | --- | --- |
| `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift` | 184 | 原样实现 `public mutating func replaceLeaf(_ old: UUID, with new: UUID) -> Bool`（`@discardableResult`），复用现有 `Node.mapLeaves` 保留全部拓扑、split ID、轴向与比例；仅当 `focused == old` 时把焦点移到 `new`；`old == new` / `old` 不存在 / `new` 已存在（含空树）直接返回 `false` 且不修改树 |
| `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSplitTreeTests.swift` | 274 | 新增 4 组单测覆盖全部 6 项要求：单叶替换、嵌套树（精确节点比对 split ID / 比例 / 叶子顺序 + 焦点与非焦点语义）、8 叶满树（7 个自定义比例 split ID + 邻居几何 + 焦点/非焦点替换）、非法输入与空树拒绝、以及全部替换场景的 Codable 编解码往返 |
| `App/iOS/Terminal/TerminalSplitWorkspaceView.swift` | 288 | 删除原第 104–138 行 `extension TerminalSplitTree { mutating func replaceLeaf(_ oldID: UUID, with newID: UUID) -> Bool }`（含满 8 叶公开 API 树重建与 `rebuilt.split(` / `splitID(holding:` 辅助逻辑）；调用方 `App/iOS/Stores/TerminalStore.swift:178,251` 零改动直连 `SSHMonCore` 原生 API |
| `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md` | — | 本交付报告 |

（注：全部修改 Swift 文件均远低于 ≤500 行上限，`TerminalSplitWorkspaceView.swift` 降至 288 行，低于 350 行 SwiftUI 视图目标。）

## 2. 删除符号与零命中验证

已删除 `App/iOS/Terminal/TerminalSplitWorkspaceView.swift` 中的整个 `extension TerminalSplitTree`（原 App 侧 `replaceLeaf(_:with:)` 临时重建实现及其局部辅助 `rebuilt.split(`、`splitID(holding:`）。

环境未安装 `rg`（`which rg` 返回 `rg not found`），使用等价 `grep -rnE` 复核（排除 `.build`）：

```sh
grep -rnE --exclude-dir=.build "rebuilt\.split\(|splitID\(holding:" App Packages || echo "ZERO_HITS"
# 输出：ZERO_HITS（0 命中）
```

另核对 `replaceLeaf` 全仓调用点：

```sh
grep -rn --exclude-dir=.build "replaceLeaf" App Packages/SSHMonKit/Sources
# 仅剩 3 处：
# Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift:48:    public mutating func replaceLeaf(_ old: UUID, with new: UUID) -> Bool {
# App/iOS/Stores/TerminalStore.swift:178:            else if let target = tree.focused ?? tree.leaves.first { guard tree.replaceLeaf(target, with: id) else { return false } }
# App/iOS/Stores/TerminalStore.swift:251:            guard tree.replaceLeaf(tree.leaves[1], with: sessionID) else { return false }
```

## 3. RED / GREEN 验证命令与结果摘要

### 3.1 RED（仅新增 6 类测试，未改生产代码）

```sh
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/spm-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/spm-module-cache \
timeout 600 swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path /Users/y/data/ios/sshmon/.build/spm-sshmonkit --filter TerminalSplitTree
```

- 结果：退出码 `1`（编译期 RED）。
- 失败摘要：`TerminalSplitTreeTests.swift` 10 处调用（`116, 140, 158, 206, 216, 234, 236, 238, 240, 247`）全部报 `error: value of type 'TerminalSplitTree' has no member 'replaceLeaf'`。

### 3.2 GREEN · SSHMonKit 定向测试（`TerminalSplitTree`）

```sh
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/spm-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/spm-module-cache \
timeout 600 swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path /Users/y/data/ios/sshmon/.build/spm-sshmonkit --filter TerminalSplitTree
```

- 结果：退出码 `0`（**PASS**）。
- 摘要：`Test Suite 'TerminalSplitTreeTests' passed ... Executed 10 tests, with 0 failures (0 unexpected) in 0.004 (0.005) seconds`（原 6 项 + 新增 4 项 `testReplaceLeaf*` 全绿）。

### 3.3 GREEN · SSHMonKit 全量 `swift test`

> 注：按 `scripts/lib/go-toolchain.sh` 要求将仓库指定的 Go 1.25 工具链（`/opt/homebrew/opt/go@1.25/bin`，`go1.25.14`）置于 `PATH` 首位并设 `GOTOOLCHAIN=local`（默认 `PATH` 上的 `go 1.24.3` 会导致 `ConnectionNetdIntegrationTests` 构建夹具报 `go.mod requires go >= 1.25.0`）。

```sh
PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
GOPATH=/Users/y/data/ios/sshmon/.build/gopath \
GOMODCACHE=/Users/y/data/ios/sshmon/.build/gopath/pkg/mod \
GOCACHE=/Users/y/data/ios/sshmon/.build/gocache \
GOFLAGS=-mod=readonly \
EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/spm-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/spm-module-cache \
timeout 600 swift test --disable-sandbox --package-path Packages/SSHMonKit \
  --scratch-path /Users/y/data/ios/sshmon/.build/spm-sshmonkit
```

- 结果：退出码 `0`（**PASS**，全部 5 个测试 target 合计 **1134 executed, 2 skipped, 0 failures**）：
  - `SSHMonTestSupportTests.xctest`：3 tests, 0 failures
  - `SSHMonSharedTests.xctest`：31 tests, 0 failures
  - `SSHMonSSHMacTests.xctest`：89 tests, 1 skipped, 0 failures
  - `SSHMonPersistenceTests.xctest`：30 tests, 0 failures
  - `SSHMonCoreTests.xctest`：981 tests, 1 skipped, 0 failures

### 3.4 GREEN · iOS 编译与 06A 模拟器验证

按 `scripts/test-all.sh` → `scripts/build-ios.sh` 同款参数执行 `xcodebuild build`（先执行 `python3 scripts/sync-signing-config.py`）：

```sh
PATH="/opt/homebrew/opt/go@1.25/bin:$PATH" GOTOOLCHAIN=local \
CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/ios-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/Users/y/data/ios/sshmon/.build/ios-module-cache \
SSHMON_SKIP_PREACTION_SYNC=1 \
CFFIXED_USER_HOME=/Users/y/data/ios/sshmon/.build/ios-user \
timeout 600 xcodebuild -project SSHMon.xcodeproj -scheme SSHMonIOS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /Users/y/data/ios/sshmon/.build/IOSDerivedData \
  -clonedSourcePackagesDirPath /Users/y/data/ios/sshmon/.build/XcodeSourcePackages \
  -packageCachePath /Users/y/data/ios/sshmon/.build/xcode-package-cache \
  -disableAutomaticPackageResolution -IDEPackageSupportDisableManifestSandbox=YES \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  CLANG_MODULE_CACHE_PATH=/Users/y/data/ios/sshmon/.build/ios-module-cache \
  SSHMON_SKIP_PREACTION_SYNC=1 'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox' build
```

- 结果：退出码 `0`，`** BUILD SUCCEEDED **`（删除 App 侧 `extension TerminalSplitTree` 后 `SSHMonIOS` 完整编译通过，确认调用方 `TerminalStore.swift:178,251` 无缝切到 `SSHMonCore` 原生实现）。

在已启动模拟器上安装并运行 `MobileIOSFeatureVerificationSuite`（含全部 P2-06A 分屏回归用例）：

```sh
xcrun simctl install 6A387E43-D49B-4E62-8676-5621EBED86DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 600 xcrun simctl launch --console 6A387E43-D49B-4E62-8676-5621EBED86DA com.sshmon.ios --run-ios-unit-tests

xcrun simctl install 7436860F-73B9-43C5-B03E-012154D958DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 600 xcrun simctl launch --console 7436860F-73B9-43C5-B03E-012154D958DA com.sshmon.ios --run-ios-unit-tests
```

- 结果（`iPad Air 11-inch (M2)` 与 `iPhone 16` 一致）：`PASSED=46 FAILED=1`。
- 全部涉及 `TerminalSplitTree` / `replaceLeaf` / 分屏工作区的 P2-06A 用例 **10/10 全部 PASS**：
  `P2-06A A1`、`A2`、`A3`（含嵌套 8 叶满树替换）、`A4`、`A5`、`A5-SearchClose`、`A5-Host`、`A6`、`A7`、`A8`。
- 唯一失败项为 `P2-06A A7-Ops`（`Diff delivery mismatch: sent=0 written1=0B written2=0`），详见第 5 节说明（与 `TerminalSplitTree` / `replaceLeaf` 无关）。

### 3.5 钩子门禁

```sh
bash scripts/check-unwired-hooks.sh
# PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).
```

## 4. `AGY-CODE-RULES §2` 自查（逐条确认无命中）

已对 3 个改动文件执行静态扫描：
```sh
grep -rnE 'objc_setAssociatedObject|ObjectiveC|static\s+(let|var)|XCODE_RUNNING_FOR_PREVIEWS|isTesting|didSet|reconcile|try\?|catch\s*\{\s*\}|Task\.yield|Task\.sleep|sleep\(|usleep|rebuilt\.split\(|splitID\(holding:' \
  Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift \
  Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalSplitTreeTests.swift \
  App/iOS/Terminal/TerminalSplitWorkspaceView.swift
```
仅命中既有不可变常量（`maxLeaves`、`dividerThickness`、`minimumPaneDimension`、`minimumCompanionTerminalWidth`、`empty`），其余全部零命中：

1. **绕过所有权**：无 `objc_setAssociatedObject` / `ObjectiveC` / 全局可变单例或缓存 / 扩展偷挂状态（已彻底删除 App 侧 `extension TerminalSplitTree`）/ 反射 / swizzle。
2. **豁免与特例**：无新增布尔标志或重入标志，无 `XCODE_RUNNING_FOR_PREVIEWS` / `isTesting` 或测试专用生产分支。
3. **事后对账**：无 `didSet` 或 `reconcile...()`；`replaceLeaf` 直接在树所有者 `TerminalSplitTree` 内通过现有 `Node.mapLeaves` 一次完成叶子替换与焦点更新。
4. **可选依赖 + 回退**：无新增可选依赖或回退默认值；无新旧路径并存或过渡开关（旧扩展已彻底删除）。
5. **吞错**：改动代码与测试零 `try?`、零空 `catch`。
6. **暂态拼凑**：无多游标/中间态拼凑。
7. **测试补丁**：无 `Task.yield()` / `sleep`；测试直接断言树节点精确相等、split ID 与比例集合、叶子顺序、邻居几何、焦点行为、非法输入无副作用与 Codable 往返。

## 5. 质询与未完成项

- **未完成项**：无（本卡白名单内接口实现、旧扩展删除、单测、全量 SSHMonKit 测试及 iOS 编译全部完成）。
- **质询 1（白名单外调用方焦点语义：`App/iOS/Stores/TerminalStore.swift:251`）**：
  - `TerminalStore.selectSession`（`:178`）替换 `tree.focused ?? tree.leaves.first`，在非空合法树中目标恒为焦点叶，迁至 Core `replaceLeaf` 后语义完全一致。
  - `TerminalStore.openSessionInRightSplit`（`:251`）在 `tree.leaves.count == 2` 时调用 `tree.replaceLeaf(tree.leaves[1], with: sessionID)`：
    - 原 App 侧临时扩展无论目标叶是否为焦点都会将焦点强行移至 `sessionID`；
    - Core 原生 `replaceLeaf` 按接口规范在替换**非焦点叶**时保持焦点不变。因此若双屏状态下用户聚焦左叶（`[A*, B]`）再对后台标签 `C` 触发「置于右侧分屏」，现在结果为 `[A*, C]`（焦点留在 `A`），与 1 叶分支（`tree.split`，聚焦 `C`）和 >2 叶分支（`dual.split`，聚焦 `C`）在焦点归属上存在差异（`P2-06A A2` 测试因前一步焦点已在右叶 `s2`，未能覆盖左叶聚焦分支）。
    - 因 `TerminalStore.swift` 不在本卡修改白名单内，未擅自改动；请 Claude 裁定是否需要在后续卡中于 `TerminalStore.swift:251` 补 `tree.focus(sessionID)`（若希望 3 条分支统一聚焦到新置入的右侧会话），或确认保持左叶焦点即预期行为。
- **质询 2（白名单外测试可收紧：`App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift:181`）**：
  - `P2-06A A3` 中的 `matchesReplaced` 此前为迁就旧扩展满树重建而用通配符 `_` 忽略了 split ID；迁至 Core 原生 `replaceLeaf` 后 split ID 已完整保留，后续触碰该文件时可顺手收紧为 `idA == idB`。
- **外部观察（白名单外，`P2-06A A7-Ops`）**：
  - 在 `iPad Air 11-inch (M2)` 与 `iPhone 16` 模拟器运行全量 `MobileIOSFeatureVerificationSuite` 时，`P2-06A A7-Ops`（`Diff companion review note delivers bracketed bytes strictly to designated terminal transport`）均报 `Diff delivery mismatch: sent=0 written1=0B written2=0`。该用例仅涉及 `FakeConnectionService`、`MobileTerminalSessionController`、`MobileDiffReviewStore` 与 `MobileDiffTerminalBridge`，完全不调用 `TerminalStore` / `TerminalSplitTree` / `replaceLeaf`，系本卡范围外既有问题，特此如实记录。

---

## 微修 1（`P2-SPLIT-replaceLeaf-fix1-agy`）

> 对应任务卡：`docs/refactor/dispatch/P2-SPLIT-replaceLeaf-fix1-agy.md`（依据 `docs/refactor/dispatch/P2-SPLIT-replaceLeaf-review-codex.last.md`）
> 工作区：`/Users/y/data/ios/sshmon`（未读取 `.git`，未执行 `git`，未执行 `kill`/`pkill`）

### 1. 改动文件清单

全部改动严格限于微修 1 白名单（及本交付报告追加）：

| 文件 | 行数 | 改动摘要 |
| --- | --- | --- |
| `App/iOS/Stores/TerminalStore.swift` | 497 | `openSessionInRightSplit`（`:251–252`）在 `guard tree.replaceLeaf(tree.leaves[1], with: sessionID) else { return false }` 成功后显式调用 `tree.focus(sessionID)`，再走原有单次 `updateLayout { $0.companionPane = nil; $0.splitTree = tree }`，使 2 叶分支与 1 叶 / >2 叶分支统一聚焦新置入的右侧会话；未改动 `TerminalFirstResponderCoordinator` |
| `App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift` | 500 | 1）新增回归用例 `P2-06A A2-LeftFocus`（`:160–173`）：双屏 `[A*, B]` 且左叶聚焦并设比例 `0.42` 时，对后台标签 `C` 调用 `openSessionInRightSplit(sC.id)`，断言结果为 `[A, C*]`、`splitTree?.focused == sC.id`、`selectedSessionID == sC.id`、`activeSession === sC`、`onActiveSessionHandoff` 触发 `[sC.id]` 且保留原 split ID 与比例；2）收紧 `P2-06A A3` 内 `matchesReplaced`（原 `:181`，现 `:196`）比较 split ID（`idA == idB`） |
| `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md` | — | 追加本「微修 1」交付节 |

（注：两个 Swift 文件均为 497 行与 500 行，均满足 `≤ 500` 行约束。）

### 2. 删除符号与零命中验证

微修 1 本身无新增删除符号（仅补齐 `TerminalStore.swift` 布局焦点策略与收紧测试）。复核本卡原已删除的旧扩展符号仍保持全仓零命中（环境未安装 `rg`，使用等价 `grep -rnE`）：

```sh
grep -rnE --exclude-dir=.build "rebuilt\.split\(|splitID\(holding:" App Packages || echo "ZERO_HITS"
# 输出：ZERO_HITS（0 命中）
```

### 3. RED / GREEN 验证命令与结果摘要

#### 3.1 RED（先增测试与收紧 `matchesReplaced`，未改 `TerminalStore.swift`）

构建 `SSHMonIOS`（先执行 `python3 scripts/sync-signing-config.py`）：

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

在 `iPad Air 11-inch (M2)` 安装并运行 `--run-ios-unit-tests`：

```sh
xcrun simctl install 6A387E43-D49B-4E62-8676-5621EBED86DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 6A387E43-D49B-4E62-8676-5621EBED86DA com.sshmon.ios --run-ios-unit-tests
```

- 结果（符合预期 RED）：`[IOS-TEST SUMMARY] PASSED=46 FAILED=2`。
- 新增回归精确复现 P1 回退：
  `[IOS-TEST FAIL] P2-06A A2-LeftFocus: Right-split replacement from left-focused dual pane results in [A, C*] with focus on C: Left-focused right-split mismatch: leaves=[F73752BF-25A0-4B12-BEFF-85475C591306, 966C6FD3-5713-4872-8613-310A4AAE00DC] focused=Optional(F73752BF-25A0-4B12-BEFF-85475C591306) handoffs=[]`
- 收紧 `idA == idB` 后的 `P2-06A A3` 通过（`[IOS-TEST PASS]`）。

#### 3.2 GREEN（修复 `TerminalStore.swift:252` 后重建并在双端模拟器验证）

重新运行上述同款 `timeout 900 xcodebuild ... -scheme SSHMonIOS ... build`：

- 结果：退出码 `0`，`** BUILD SUCCEEDED **`。

在 iPad 与 iPhone 模拟器安装并运行 `--run-ios-unit-tests`：

```sh
# iPad Air 11-inch (M2)
xcrun simctl install 6A387E43-D49B-4E62-8676-5621EBED86DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 6A387E43-D49B-4E62-8676-5621EBED86DA com.sshmon.ios --run-ios-unit-tests

# iPhone 16
xcrun simctl install 7436860F-73B9-43C5-B03E-012154D958DA /Users/y/data/ios/sshmon/.build/IOSDerivedData/Build/Products/Debug-iphonesimulator/SSHMonIOS.app
timeout 900 xcrun simctl launch --console 7436860F-73B9-43C5-B03E-012154D958DA com.sshmon.ios --run-ios-unit-tests
```

- `iPad Air 11-inch (M2)` 结果：`[IOS-TEST SUMMARY] PASSED=47 FAILED=1`。
- `iPhone 16` 结果：`[IOS-TEST SUMMARY] PASSED=47 FAILED=1`。
- 双端全部 P2-06A 分屏用例 **11/11 全部 PASS**：
  `P2-06A A1`、`A2`、`A2-LeftFocus`（新增回归转绿）、`A3`（含 `idA == idB` 收紧校验）、`A4`、`A5`、`A5-SearchClose`、`A5-Host`、`A6`、`A7`、`A8`。
- 唯一失败项仍为 `P2-06A A7-Ops`（`Diff delivery mismatch: sent=0 written1=0B written2=0`），任务卡明确由 Claude 另行排查，本卡不处理。

#### 3.3 钩子门禁

```sh
timeout 900 bash scripts/check-unwired-hooks.sh
# PASS: All non-allowlisted optional hooks are wired (141 scanned, 125 wired, 16 allowlisted across 693 files).
```

### 4. `AGY-CODE-RULES §2` 自查（逐条确认无命中）

已对微修 1 涉及的 2 个 Swift 文件执行静态扫描：

```sh
grep -rnE 'objc_setAssociatedObject|ObjectiveC|static\s+(let|var)|XCODE_RUNNING_FOR_PREVIEWS|isTesting|didSet|reconcile|try\?|catch\s*\{\s*\}|Task\.yield|Task\.sleep|sleep\(|usleep|rebuilt\.split\(|splitID\(holding:' \
  App/iOS/Stores/TerminalStore.swift \
  App/iOS/Testing/MobileIOSFeatureVerificationSuite+TerminalSplitTests.swift
```

仅命中既有只读计算属性 `TerminalStore.swift:35`（`public static var defaultMaxTerminalLeaves: Int`），其余全部零命中：

1. **绕过所有权**：无 `objc_setAssociatedObject` / `ObjectiveC` / 全局可变状态或注册表 / 扩展偷挂状态 / 反射 / swizzle；布局焦点策略落在所有者 `TerminalStore.openSessionInRightSplit`，UIKit first responder 仍归 `TerminalFirstResponderCoordinator` 独占（未改动）。
2. **豁免与特例**：无新增布尔参数、重入标志、`XCODE_RUNNING_FOR_PREVIEWS` / `isTesting` 或测试专用生产分支。
3. **事后对账**：无 `didSet` 或 `reconcile...()`；在单次 `updateLayout` 提交前直接更新 `tree.focus(sessionID)`，原子触发 `onActiveSessionHandoff`。
4. **可选依赖 + 回退**：无新增可选依赖、回退默认值或新旧并存路径。
5. **吞错**：零 `try?`、零空 `catch`。
6. **暂态拼凑**：无多游标/中间态拼凑。
7. **测试补丁**：无 `Task.yield()` / `sleep`；测试直接断言树叶顺序 `[A, C*]`、树焦点与选中会话、活跃会话切换回调及保留的 split ID 与比例。

### 5. 质询与未完成项

- **质询**：无。
- **未完成项**：无（`P2-06A A7-Ops` 按卡明确排除，由 Claude 另行排查）。
