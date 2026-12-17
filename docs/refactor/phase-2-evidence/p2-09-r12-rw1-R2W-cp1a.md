# P2-09 返工 1 · R2-W · 检查点 1a（仅 P0-4）

范围：返工卡「检查点 1 · R2-W · P0-4」——iOS 凭据清单加载状态机。未做 P1-7、K1-1/2、MAS 探针（等主代理验收后通知）。
未改 `mesh/**`、`scripts/**`、`Packages/**`、其他 `docs/**`；未提交、未 stash/checkout/reset。

## 1. 改动文件

| 文件 | 改动 |
|---|---|
| `App/iOS/Stores/FleetConfigurationManifest.swift` | 清单新增 `retiredLegacyRecords`；新增可信判定 `trustProblem(scope:)`；磁盘读取统一分类为 `FleetConfigurationSnapshot`（区分「文件不存在」与其他读取失败）；新增写入协调 `FleetConfigurationWriteLock`（`flock`）；删除旧的 `load`/`committedVersion`/`commit(expectedVersion:)` |
| `App/iOS/Stores/FleetCredentialVault.swift` | 加载状态机（`LoadState`/`Block`/`Operation`/`Refusal`、`permits`、唯一迁移函数 `adopt`、锁内 `revalidate`）；commit 全程持锁；GC 持同一把锁、不等待、只扫当前账号作用域、只回收已证明归属的旧版条目；`migrateLegacy` 先检查 commit 许可 |
| `App/iOS/MobileKeychainStore+Revisions.swift` | `RevisionKey.base`、`RevisionKey.base(ofAccount:scope:)`（按作用域严格解析修订条目名） |
| `App/iOS/Stores/FleetConfigurationStore.swift` | 迁移全部调用方：`loadLocalConfigurations` 只在 `permits(.publish)` 时发布；4 处 `try? collectGarbage()` 合并为唯一的 `collectGarbageLazily()`；`canCommitConfirmedPasswords` 改为 `permits(.commit)` |
| `App/Tests/Prototypes/AirTTYP209R2ManifestLoadScenarios.swift`（新增） | P0-4 零删除场景 17 项 |
| `App/Tests/Prototypes/AirTTYP209R2TransactionSimulator.swift` | 新增 `manifest` 阶段；测试 Keychain 后端 `R2Backend.failAttributeReads`（模拟锁定时属性查询/枚举失败） |
| `App/Tests/Prototypes/AirTTYP209R2RestartScenarios.swift` | `vault.loadFailure == nil` → `vault.state == .committed` |
| `App/Tests/Prototypes/run-ios-p209-r2.sh` | 编译新场景文件；新增 `manifest` 阶段（默认运行全部阶段）；可选 `AIRTTY_R2_PHASES` 只跑部分阶段 |

## 2. 符号

**删除**
- `FleetCredentialVault.loadFailure`（分散的「加载失败」判定）
- `FleetConfigurationDisk.Failure`（`.staleCommit`、`.corrupt`）
- `FleetConfigurationDisk.load(scope:)`（`try? Data(contentsOf:)` 和旧版文件 `try?` 解码会把读取失败当成「从未保存」）
- `FleetConfigurationDisk.committedVersion()`、`FleetConfigurationDisk.commit(_:expectedVersion:)`（CAS 改为锁内 `revalidate`）
- `commit` 内对同一对象自比较的 `guard manifest.version == pinned`
- 静态 `applyRevisions(to:)`（改为实例方法，同时维护 `retiredLegacyRecords`）
- GC 中用 `.account(.password).replacingOccurrences(...)` 拼 base 的写法、扫描所有 `rev/` 条目及所有旧版固定键条目的逻辑
- `FleetConfigurationStore` 中 4 处 `try? credentialVault.collectGarbage()`

**新增**
- `FleetConfigurationManifest.retiredLegacyRecords`、`liveRecordKeys`、`trustProblem(scope:)`
- `FleetConfigurationSnapshot`（`.committed` / `.absent` / `.legacy` / `.failed(Block)`）
- `FleetConfigurationDisk.read(scope:)`、`write(_:)`、`legacyManifest(...)`、`readIfPresent(_:)`
- `FleetConfigurationWriteLock`（`exclusive`、`exclusiveIfFree`）
- `FleetCredentialVault.Block`、`LoadState`、`Operation`、`Refusal`、`state`、`permits(_:)`、`require(_:)`、`adopt(_:)`、`revalidate()`、`writeAndPublish(...)`、`sweep()`；`collectGarbage()` 改为返回删除数（`@discardableResult`）
- `MobileKeychainStore.RevisionKey.base`、`base(ofAccount:scope:)`
- `FleetStore.collectGarbageLazily()`
- 测试：`R2ManifestLoadScenarios`、`R2Checks`、`R2Backend.failAttributeReads`

**清单格式变化**：`retiredLegacyRecords` 是必填字段。没有已发布用户（no-released-users），不做旧格式兼容。开发机上 R2 之前的清单会被判为 `.corrupt`（阻断提交和回收，不会删数据），删掉 App 数据后即可恢复。

## 3. 状态机

唯一的状态迁移函数是 `adopt(snapshot)`，数据来源是 `FleetConfigurationDisk.read(scope:)`。init、`reload()` 以及锁内的 `revalidate()` 都走它。

| 状态 | 进入条件 | 发布 | 提交 | GC |
|---|---|---|---|---|
| `.committed` | 清单可解码，且 `trustProblem == nil`（scope 一致、version 非空、记录 ID 唯一、每个 material 有对应记录且修订/字段完整、每条记录的 `credentialRevision` 与 material 一致、legacy/retired 集合结构自洽） | ✓ | ✓ | ✓（当前作用域，基于锁内核实的最新提交） |
| `.firstInitialization` | 清单、`servers.json`、`jumps.json` 均确认 ENOENT，且本 Vault 从未加载/提交过清单 | ✓（空） | ✓（首次原子提交） | ✗ `noTrustedCommit`，直至首次可信提交 |
| `.legacy` | 无清单，旧版文件完整读出并解码 | ✓（受限加载） | ✓（受控迁移：`migrateLegacy` / 明确编辑保存，首次提交即写清单并移除旧文件） | ✗ `legacyUnconfirmed`（不清理未确认归属的材料） |
| `.blocked(.unreadable)` | 任一文件存在但读取失败（锁定、权限、I/O） | ✗（保留此前可信状态） | ✗ | ✗ |
| `.blocked(.corrupt)` | 清单或任一旧版文件无法解码 | ✗ | ✗ | ✗ |
| `.blocked(.scopeMismatch)` | 清单 `accountScope` 与 Vault 不同 | ✗ | ✗ | ✗ |
| `.blocked(.incomplete)` | 可解码但引用结构不完整 / 修订缺失 / version 缺失 | ✗ | ✗ | ✗ |
| `.blocked(.vanished)` | 本 Vault 曾加载或提交过清单，之后清单消失（或只剩旧版文件） | ✗ | ✗ | ✗ |

- **版本过期 / 并发写入**：提交（开始时和发布前）与 GC 都在锁内调用 `revalidate()`，要求磁盘上恰好是本 Vault 持有的状态。磁盘上是另一个可信版本时抛 `Refusal.stale`：提交被拒、GC 被拒，过期版本不发布；`reload()` 才会采用新版本。磁盘变为不可信或消失时迁移到 `.blocked` 并拒绝。被拒的提交会清理自己刚写的未引用修订，不会删除任何已提交条目。
- **写入协调**：`FleetConfigurationWriteLock` 对 `<配置目录>/.fleet-manifest.lock` 加 `flock`，跨 Vault 实例、线程和进程生效。提交持锁覆盖「revalidate → 写新修订 → 校验 → revalidate → 原子发布清单」。GC 持同一把锁完成全部回收，用 `LOCK_NB` 取锁，有写入在进行时立即返回 `writeInProgress`，不删除任何东西，下次提交或启动时重试。这样提交期间发起的 GC 不会看到「已写入、未发布」的修订。回收仍在调用方发布内存和注册表之后进行（B.16 延迟回收），每次回收都以锁内核实的最新提交为准。
- **账号作用域**：GC 只处理格式正确的 `rev/<当前scope>/<kind>/<uuid>/<rev>/<field>` 条目，其他 scope 的条目和格式不对的条目都不动。旧版固定键条目（没有账号标识）只有当所属记录在 `retiredLegacyRecords` 中时才回收。只有某次可信提交把它移出 `legacyRecords`（迁移或删除记录），才算证明了这条记录属于本 scope。其余旧版条目一律保留。GC 确认已清空的 retired 记录会在下一次提交时从集合中去掉。
- **运行中保护**：读写保护不只在启动路径生效，`reload()`、`commit()`、`collectGarbage()` 都会经过 `require` + `revalidate`。`FleetStore.loadLocalConfigurations` 在不可发布时直接返回，保留已发布的可信状态，并通过 `setPollError` 显示原因。

## 4. 零删除场景 → 测试

全部位于 `App/Tests/Prototypes/AirTTYP209R2ManifestLoadScenarios.swift`，运行在模拟器真实 Keychain（测试 App 自己的 access group）和真实文件上。每项都在受保护操作前给本场景的 Keychain service 拍快照，要求原有条目全部保留。断言不会在第一处失败就停，而是收集全部失败。场景是单线程的，没有 sleep。并发 GC 通过提交自身 `.materialsVerified` 边界钩子同步注入，并对注入次数计数（barrier）。

| 要求场景 | 测试名 | 旧实现 |
|---|---|---|
| 损坏清单（启动 + 运行中 reload） | `testP04CorruptManifestZeroDeletion` | RED（启动 GC 删光 4 项；修复后材料丢失） |
| 可解码但引用不完整 / 修订缺失 / scope 不符 / version 缺失 | `testP04DecodableIncompleteManifestZeroDeletion.{materials-dropped,revision-mismatch,servers-dropped,scope-mismatch,version-missing}` | 5 项全 RED（删除或接受提交、覆盖文件） |
| 锁定（清单不可读，`chmod 000`；启动 + 运行中 reload） | `testP04LockedManifestZeroDeletion` | RED（读失败按「未保存」处理，GC 删光） |
| 锁定（Keychain 属性枚举 `errSecInteractionNotAllowed`） | `testP04LockedKeychainGCZeroDeletion` | **BASELINE GREEN** |
| 其他账号材料 + 无法证明归属的旧版条目 | `testP04OtherAccountAndUnprovenLegacyMaterialSurviveGC` | RED（两者都被删） |
| 运行中清单消失（不 reload / reload 后） | `testP04ManifestVanishingWhileRunningZeroDeletion` | RED（reload 后回到空清单、GC 删光、接受首次提交） |
| 并发提交期间 GC | `testP04GCDuringInFlightCommitZeroDeletion` | RED（删除未发布的 R1，提交后读取 `incomplete`） |
| 版本过期的 Vault 回收 | `testP04StaleVaultNeverCollectsNewerCommit` | RED（删除较新提交的修订）；其中「过期提交被拒」一项为 BASELINE GREEN |
| 首次安装可保存第一台服务器（且首次提交前不 GC） | `testP04FirstInstallSavesFirstServer` | RED（首次提交前 GC 删除前次安装残留与无归属旧版条目）；保存本身为 BASELINE GREEN |
| 旧版 `servers.json`/`jumps.json` 读失败 ≠ 从未保存 | `testP04LegacyFileReadFailureIsNotFirstInstall.{servers-corrupt,servers-unreadable,jumps-corrupt}` | 3 项全 RED（被当成首次初始化/部分加载，提交并删除旧文件） |
| 可信旧版配置：受限加载、受控迁移、不清理未确认材料 | `testP04TrustedLegacyConfigurationKeepsUnconfirmedMaterial` | RED（GC 删掉其他账号、未确认修订、无归属旧版条目） |

旧实现已正确保护的子项（RED 日志中未出现的断言）：运行中 reload 遇到损坏清单时内存仍保留可信清单，且提交被拒（`disk.commit` 的版本读取会失败）；锁定 Keychain 时 GC 零删除；过期 Vault 提交被拒；首次安装能保存。

## 5. RED / GREEN

- RED：`docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp1a-red.log`
  - 命令：`AIRTTY_R2_PHASES=manifest App/Tests/Prototypes/run-ios-p209-r2.sh BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2 <dir>`
  - 当时只加了测试，实现文件是旧版（日志尾部附 sha256）。结果：17 项中 16 FAIL、1 PASS（BASELINE GREEN）。全部是行为断言失败，没有编译失败。
- GREEN：`docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp1a-green.log`
  - 命令：`App/Tests/Prototypes/run-ios-p209-r2.sh BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2 <dir>`（全部阶段：inprocess 15 + manifest 17 + 真实进程重启 9）
  - 结果：runner exit=0，PASS=41、FAIL=0，编译警告 0。既有 R2 场景（含 `testR2AuthorizedMigrationOfRealEncryptedLegacyRSAPEM` 的「旧版固定键已回收」、各崩溃边界重启场景）全部保持通过。
- iOS App 编译（覆盖 `FleetStore` 调用方）：`docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp1a-ios-build.log`
  - 命令：`xcodebuild -scheme SSHMonIOS -destination "generic/platform=iOS Simulator" -derivedDataPath .build/rw1-r2w-dd …`（Go 1.25.14）
  - 结果：`BUILD SUCCEEDED`，改动文件 0 警告。之后只把 `legacyRecordKey(forAccount:)` 的可见性改回 `private`，模拟器 runner 已重新验证。

## 6. 未完成项 / 说明

- `FleetStore` 层（`loadLocalConfigurations` 不可发布时保留已发布状态；`canCommitConfirmedPasswords`）只有编译验证。行为测试都在 Vault 层，因为 runner 不编译 `FleetStore`。验收要求第 3 条「实际 `FleetConfigurationStore` 调用链专项」归 P1-7 / 后续检查点。
- `.blocked(.vanished)` 只在本进程内记忆（按卡片表述）。进程重启后如果清单确实不存在，会按 `.firstInitialization` 处理：可以首次提交，首次可信提交之后才允许 GC 回收同 scope 的未引用修订。无归属的旧版条目在这种情况下依然保留。
- 运行中被阻断后（例如 vanished），只有 `reload()` 读到可信状态才会恢复。`FleetStore` 目前只在 `localServers.isEmpty` 时重试加载，没有新增 UI 重试入口（零假按钮）。

## 7. 待登记 BACKLOG（未动手）

1. `FleetStore.editableSecrets(for:)` 仍是 `(try? currentMaterial) ?? .init()`，读失败会变成空。属于 P1-7（编辑器区分未修改 / 主动清空 / 读取失败），按卡片放在检查点 1 的下一步。
2. `MobileIOSFeatureVerificationSuite` 中多处 `FleetStore()` 使用默认配置目录和 `.shared` Keychain，会在 App 内对真实数据创建 Vault 并触发启动加载和 GC。新状态机下多实例过期 GC 已被拒绝，不再有删数据风险，但测试套件仍不应接触真实配置，建议改为注入临时目录和独立 Keychain service。
3. 账号层落地（B.18-3 / R2-Q4 accountScope）后，账号切换时 Vault 的 `scope` 需要随之重建；当前固定为 `localAccountScope`。
4. 结构校验没有包含「`jumpChannelID` / `parentJumpChannelID` 指向不存在的跳板」。原因是旧版配置可能含悬空引用，加入后会永久阻断保存。是否把它纳入可信判定、旧版是否允许，需要裁定。
