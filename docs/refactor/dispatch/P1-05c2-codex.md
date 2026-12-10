你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5c-2：控制面调用方改走连接服务（测试连接、密钥、部署公钥、端口转发、信任、偏好），删除 App 侧的引擎与绕过计算，并修两个不稳定的测试**。

**执行方说明**：本步获准修改 `App/macOS/**`、`App/Tests/**`、`Packages/SSHMonKit/**`，以及 `mesh/netd` 中与下文 F 项有关的测试和代码、`mesh/conn/engine.go`（G 项）。不得修改 `App/iOS/**`（5d）、`Packages/SwiftTerm/**` 和 P1-00。工作区是干净的（HEAD 已包含 5c-r 与 P1-03i 的提交）。不要 commit。
产品尚无正式用户：不兼容旧版本，不做数据迁移，旧写法直接删除（新建 → 迁移全部调用方 → 删除旧实现，三步都做完）。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-05.md` §5c、§5f
3. `docs/refactor/cards/P1-00-interface.md` §7 #12 至 #14（trust、preferences、maintenance），§8 第 4 条（绕过优先级），§10 Q34（偏好只存在 Go 侧）、Q35、Q47
4. `docs/refactor/cards/P1-05.progress.md` 中 5c-1 与 5c-r 的审查，以及 5c-1 结果里的「交接 5c-2」

## 现状（已核实）
- **维护操作**：`AppModel+NativeSSH.swift`（464 行）用 `resolveNativeSSHBackend` 和 `makeNativeSSHConfiguration`（`engineMode = .native`）自己完成测试连接、生成密钥、部署公钥和端口转发同步。`AppModel+Identities.swift` 的 `probeJumpChannel`、`generateEd25519Key*` 也一样。服务端已经提供 `maintenance.test`、`generateKey`、`deployKey`、`cwd`、`agents`，以及 `syncForwards`。
- **Fleet**：`ConnectionController.swift` 中有 `startLegacyPortForwardSync`、`syncNativePortForwards`、`clearNativePortForwardsIfNeeded`，以及通过 `resolvesToBypass(globalEnabled: sshBypassTUNProvider ...)` 计算绕过。`resetHostTrust` 和 `deleteCredentials` 调用 `AirTTYHostCredentialMaintenance`。
- **端口转发**：`AppModel+TerminalFeatures.swift` 的 `startMeshDirectPortForwardInProcess` 中还保留着 `LegacyForwardStartResp` 回退解析。
- **信任与凭据**：`SSHMonSSHMac/SSH/AirTTYHostCredentialMaintenance.swift` 是从旧代码搬过来的，经由进程内后端和 `SSHKnownHostsStore` 改写 known_hosts。
- **绕过**：`ServerDefinition.tunBypassPolicy.resolvesToBypass`、`sshBypassTUNProvider`、`RuntimeOptions.preferredSSHBypassTUNEnabled`、`sshBypassTUNEnabled` 等分布在 9 个文件中；`SystemAndCrossDevicePageView`、`SSHJumpChannelsView` 有绕过开关。按 Q34，偏好只在 Go 侧存储，读写入口是 `/v1/conn/preferences`；按 §8 第 4 条，优先级为 `Target.bypassOverride` → `preferences.perHost[serverId]` → `preferences.bypassTUN`。
- **引擎**：`SSHEngineMode`、`ServerDefinition.engineMode`、`SSHConnectionConfiguration.engineMode` 仍在使用；`ServerInspectorEngineSection` 提供每台服务器的引擎选择。但 `AirTTYTarget` 没有引擎字段，引擎由 Go 的 planner 决定。这个选择器已经不起作用，属于假控件。
- **Bot**：`AppModel+WorkbenchBotIO.swift` 的 `executeBotRemoteShell` 自己计算 `bypassTUN`，自己准备 `netdURL`。

## 范围

### A. 维护操作全部走 `maintenance`
- 测试连接、生成密钥（包括 Ed25519 和身份或跳板通道用的密钥）、部署公钥、跳板通道探测，全部改用 `connectionService.maintenance`。结果模型直接使用服务返回的 `AirTTYProbeReport` 等契约类型；App 侧如果还有与之重复的报告类型（例如 `SSHConnectionProbeReport`），迁移后删除。拓扑视图（`buildServerTopology`、`buildJumpEditorTopology`、`SSHTopologyModelBuilder`）改为读取服务的报告。
- Secure Enclave 密钥生成属于本机 Keychain 操作，不经过连接服务，可以留在 App 侧，但要与网络操作分开，放进凭据或身份相关的文件，不要留在 `AppModel+NativeSSH.swift`。
- 删除 `resolveNativeSSHBackend`、`makeNativeSSHConfiguration`、`disconnectNativeSSH`、`makeDemoProbeReport` 中已经没用的部分。演示模式按现有约定使用假服务（`FakeConnectionService`），不要在生产代码里保留演示分支；如果做不到，写进「质询」。最后 `AppModel+NativeSSH.swift` 应当被删除，或者只剩与引擎无关的内容并改名。

### B. 端口转发只走 `syncForwards`
- Fleet 的端口转发同步、断开时的清理，以及终端功能中的转发，都改用 `connectionService.syncForwards`。删除 `startLegacyPortForwardSync`、`syncNativePortForwards`、`clearNativePortForwardsIfNeeded`、`startMeshDirectPortForwardInProcess` 及其中的 `LegacyForwardStartResp`。断开时清理转发，用 `syncForwards` 传空规则完成。
- `portForwardStatuses` 和 `refreshPortForwardStatuses` 改为读取服务返回的 `AirTTYForwardStatus`，以及事件流中对应会话的状态。

### C. 信任与凭据
- 「重置主机信任」改用 `trust.reset(host:port:)`；如果 UI 有「接受新指纹」，改用 `trust.accept`。删除 `AirTTYHostCredentialMaintenance.swift`。`SSHKnownHostsStore` 在 App 侧不再有任何写入调用（5f 删除整个类型，本卡先让它只剩被旧引擎文件引用的部分，并在结果中列出）。
- 「删除已保存的凭据」是本机 Keychain 操作，移到凭据代码中（与 `SSHCredentialReference` 放在一起），不要叫 Maintenance。

### D. 绕过只有一个来源
- 全局开关：设置页读写 `preferences.get()` / `update()`。如果 `bypassTUNSupported == false`，开关照常**显示但禁用（置灰）**，并在下方用现有的说明文字样式（secondary 色的 footnote）说明原因，例如「当前平台不支持 TUN 绕过」。不要隐藏开关，也不要弹窗。VoiceOver 读出禁用状态和这条说明。
- 每台服务器的覆盖控件遵循同一规则：平台不支持时置灰，并显示同样的说明。
- 每台服务器的覆盖：删除 `ServerDefinition.tunBypassPolicy`，服务器检查器改为读写 `preferences.perHost[serverId]`。`AirTTYTarget.bypassOverride` 只用于单次请求的临时覆盖；如果没有调用方需要它，构造时一律为 `.inherit`。
- 删除 `resolvesToBypass`、`sshBypassTUNProvider`、`preferredSSHBypassTUNEnabled`、`sshBypassTUNEnabled`、`SSHConnectionConfiguration.bypassTUN`，以及 App 侧其他计算绕过的代码。Bot 的 `executeBotRemoteShell` 不再自己计算绕过和 `netdURL`，改走 `connectionService.exec`。
- UI 改动（删除开关、移动位置）按 `.claude/skills/apple-design/SKILL.md` 的五个维度自查，Critical 和 High 必须为 0。保留现有的视觉风格，不新增组件。

### E. 引擎选择改为接到 Q48（P1-03i 已合入）
- 删除 App 侧旧的 `SSHEngineMode`、`ServerDefinition.engineMode`、`SSHConnectionConfiguration.engineMode` 及其所有判断。服务器配置改存 `AirTTYEnginePreference`（默认 `.auto`），由 `SSHConnectionConfiguration.connectionTarget` 唯一一处写入 `AirTTYTarget.engine`。
- `ServerInspectorEngineSection` 保留并重新接线，具体按 P1-00 Q48 的 UI 规则：
  - 选项为「自动（推荐）/ 内置 / 系统 OpenSSH」。
  - 下方显示 `maintenance.engineOptions(target:)` 给出的自动结果和原因，例如「当前使用：系统 OpenSSH（原因：FIDO2 密钥）」。
  - 不可用的选项置灰，并用 secondary 色的 footnote 写明原因。
  - 选择 OpenSSH 时，提示会失去自动重连、Mesh 路由和延迟显示。
  - 原因码的中英文写进 `Localizable.xcstrings`。
- `engineOptions` 在打开检查器、目标配置变化时查询一次（由事件触发，不轮询）。查询失败时，在同一区域显示错误，不要静默隐藏。
- 测试：每个原因码都能映射到文案；置灰规则正确；选择的值能写进 `AirTTYTarget.engine`。截图要包括「自动且需要 OpenSSH」「内置被置灰」两种状态。

### F. 两个不稳定的测试（BACKLOG）
- `mesh/netd/m5_control_test.go` 的 `TestM5BrokerBridgeLRUEvictionPreservesActiveSession`：在未改动的基线上跑 race 100 次，失败 3 次。先查清根因：是测试自身反复读取时更新了 LRU 访问顺序，还是生产代码的 LRU 确实有缺陷。按根因修复测试或生产代码，不得加容差、重试或 sleep。验收：`go test -race -count=100 -run TestM5BrokerBridgeLRU ./netd` 全部通过。
- `DarwinCollectorTests.testDarwinBasicSubsecondUptimeAvoidsSameSecondRateHoles`：现在用真实时钟断言采样间隔小于 0.95 秒。改为向采集器注入时钟源，确定性地验证亚秒分辨率。验收：连续运行 50 次全部通过。
- 修完后在 BACKLOG 中把这两行标为 ✅。

### G. Q48 增补的原因码 `proxyCommand`（3i 审查）
- 获准修改 `mesh/conn/engine.go` 及其测试和 golden。`assessEngines` 中，因 ProxyCommand 无法执行而导致 sshcore 不可用时，原因改为 `proxyCommand`；删除 `selectEngine` 中「只有一个原因且恰好是 `platformUnsupported`」的特殊判断，强制 sshcore 失败时统一按原因返回。Swift 的 `AirTTYEngineReason` 增加 `proxyCommand`；检查器的文案中加入对应的中英文。
- 测试：在 iOS 能力（无 OpenSSH）下，配置了 ProxyCommand 的目标：auto 失败，sshcore 不可用且原因为 `[proxyCommand]`，openssh 不可用且原因为 `[platformUnsupported]`。

## 硬性要求
- Swift 文件不超过 500 行；Swift 6 严格并发；不新增依赖；不修改系统网络配置；不 commit；不修改 P1-00。
- 不得出现 `Task.sleep`、轮询、固定超时、一次性标志、默认返回值的扩展；不得用 `try?` 吞掉影响结局的错误；不得出现没有接通后端的 UI 动作（`scripts/check-unwired-hooks.sh` 中，除了已知的 iOS `onConnected`，不得有新的命中）。
- 以下扫描在 `App/macOS` 和 `Packages/SSHMonKit/Sources` 中必须零命中（注释也算）：
  ```sh
  git grep -n -w "SSHEngineMode\|engineMode\|resolvesToBypass\|sshBypassTUNProvider\|preferredSSHBypassTUNEnabled\|sshBypassTUNEnabled\|tunBypassPolicy\|LegacyForwardStartResp\|AirTTYHostCredentialMaintenance\|resolveNativeSSHBackend\|makeNativeSSHConfiguration\|startLegacyPortForwardSync\|syncNativePortForwards" -- App/macOS Packages/SSHMonKit/Sources
  ```
  如果某个符号仍被 5d（iOS）或 5f 要删的旧引擎文件引用，可以暂时保留，但必须在结果中逐一列出引用位置。

## 自查（写进结果）
1. 每个控制面操作（测试、生成密钥、部署、转发、信任、凭据、偏好）走哪个服务接口，原来的实现删了没有。
2. 绕过设置从 UI 到 Go 的完整路径。
3. 删除的文件、符号和行数；仍保留并留给 5d、5f 的符号及原因。
4. 两个不稳定测试的根因。
5. 还有没有补丁写法？有没有更好的设计？

## 验收
在仓库根目录：
```sh
cd mesh && go vet ./... && go test ./... && go test -race -count=100 -run TestM5BrokerBridgeLRU ./netd && cd ..
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
./scripts/test-all.sh
```
- 已知可以不修：iOS 构建在 5d 之前失败；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`。
- macOS App 测试必须全部通过。
- 端到端：用回环 SSH 夹具，经真实 netd 完成测试连接、部署公钥并用该密钥登录、开启一个端口转发并通过它传输数据、修改全局绕过偏好后读回。可以写成默认跳过的 XCTest。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5c-2（Codex）」一节。不要写 `P1-05.result.md`。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05c2-test.log`。
- 涉及 UI 的改动，截图放到 `docs/refactor/phase-1-evidence/p1-05c2-*.png`：至少包括服务器检查器的引擎选择（见 E 项要求的两种状态），以及设置页的绕过开关在「支持」和「不支持（置灰并显示说明）」两种状态下的样子。
