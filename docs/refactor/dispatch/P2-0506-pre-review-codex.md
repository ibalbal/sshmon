# 窄审：05C/06C 共用接口前置卡（只读，中文，省额度，只报 P0/P1，≤ 12 行）
目标：让 Mac / iOS 终端整体接入新内核（05C / 06C）所需的共享接口一次补齐，不放宽 §6.2 / §13.10 授权栅栏，不留旁路。请对照 Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointStore.swift、TerminalCheckpointAuthority.swift、TerminalSessionRestoration.swift 与 cards/P2-00-interface.md §6.2 修订 / §13.10，挑战下面的 Claude 裁定：哪条会削弱授权或引入第二条路径？I-1.2 跨节点列举是否安全？I-4 deferredAttach 是否与现有恢复令牌模型冲突？
---
# P2-0506-pre · 05C / 06C 共用接口前置卡（agy，单进程）

**唯一目标**：把 05C 和 06C 方案都发现的共用接口缺口一次补齐，合入后两张卡才派发。契约由 Claude 在下面冻结；本卡只实现，不扩展。

先读 `docs/refactor/cards/AGY-CODE-RULES.md`。依据：`cards/P2-05C.plan.md` §6 Q1–Q4、`cards/P2-06C.plan.md` §六 Q1–Q3、`cards/P2-00-interface.md` §6.2 修订、§13.10 授权栅栏。

## Claude 裁定（2026-12-22，冻结）

### I-1 存档访问（05C Q1 / 06C Q1）
1. `TerminalCheckpointStore` 公开 `public nonisolated func access(for context: TerminalCheckpointContext) -> AirTTYCheckpointAccess?`，委托给 `authority.access(context)`。不绕过任何校验。
2. 公开按登录周期跨节点列举：`public func all(for login: CheckpointLogin) async throws -> [AirTTYCheckpointRead]`。只列 `key.account == login.account`，且登录仍有效的存档。每份 `AirTTYCheckpointRead` 仍绑定精确的 `(accountID, hostNodeID, sessionID)` 文件版本；Core 恢复时照旧按 `TerminalCheckpointContext(login:hostNodeID:)` 复核。用途：离线对端的存档也能出现在「上次画面」。
3. 登出清理只依赖登录，不依赖节点身份：若现有 API 做不到不带 `hostNodeID` 的整账号删除，就补 `public func removeAll(for login: CheckpointLogin) async throws`。弱网或节点身份为空时也必须能执行。实现前先查现有登出路径，已有等价能力就复用并在报告中说明。
4. 列表中直接「忘记」未打开的存档：**复用** `TerminalSessionCore(restoring: read, restorationMode: .historyOnly)` + `forget(terminating: false)`，不新增 Store 删除入口。补一条测试：不调用 `start()` 的 `.historyOnly` Core 能取得删除许可并删除成功；取不到时修 Core 的注册时机，不开旁路。

### I-2 鼠标上报（05C Q2-1 / 06C Q2）
- SwiftTerm 新增值类型 `TerminalMouseEvent`：动作 press / release / drag / move / wheelUp / wheelDown；按钮；0 起始的 `col`、`row`；修饰键；可选像素坐标（用于 SGR-Pixel）。
- 编码 `Terminal.encode(_ mouse: TerminalMouseEvent) -> [UInt8]`，按实时鼠标模式（X10 / VT200 / button-event / any-event，以及 UTF-8 / SGR / SGR-Pixel / URXVT 编码）生成字节；当前模式不接受该事件时返回空。
- `TerminalInput` 增加 `case mouse(TerminalMouseEvent)`，由 `TerminalSessionParserDriver` 在 `parserQueue` 上编码后写入，与 `.key` 同构；**不触发输入跟随**（§13.7）。
- `TerminalModeSnapshot` 暴露平台需要的最小信息：鼠标上报是否开启，以及是否接受 motion 事件（平台据此决定滚轮归远端还是归本地，见交互规范 §5）。

### I-3 引擎维护操作（05C Q2-2/3）
- `TerminalSessionCore.clearScrollback()`：在 `parserQueue` 上清主屏回滚历史并让渲染失效。⌘K 的「在线时补发 Ctrl-L」由平台决定，不在 Core 里做。
- `TerminalSessionCore.resetTerminalModes()`：在 `parserQueue` 上执行 `resetModesPreservingHistory()` 加解析器状态复位，同步刷新 `modes` 并让渲染失效。

### I-4 后台标签延迟附着（05C Q3，用户裁定 C；06C 同样适用）
- 采用方案 A：`TerminalRestorationMode.deferredAttach`。
  - `start()` 只解码并发布本地存档（进入 restored 状态，受显示保护，可提供标题和目录），保留合法恢复令牌，**不启动 transport**。
  - 新增 `attachIfDeferred()`：在 `authority.lock` 内复核原令牌后启动唯一的 transport。期间已被撤权或忘记的，拒绝启动并返回结果。重复调用幂等。
- 不允许出现第二条启动路径：`.automatic` 等价于 `start()` 后立即 `attachIfDeferred()` 的同一实现。

### I-5 删除归属修正（05C Q4、06C Q3）
- `Apple/TerminalViewDeadline.swift` 从 05C 删除清单移入 06C 共同删除清单。
- 删除 `AppleTerminalView.swift` 时，macOS 的 `TTColor` / `TTFont` / `TTRect` / `TTBezierPath` / `TTImage` 别名迁入 `Mac/MacExtensions.swift`（属于 05C-A，不在本卡）。
- `TerminalSessionInputAdmission`：05C、06C 迁移完成后若已没有生产调用方，由 06C-E 删除。

## 范围（唯一编辑者 = 本卡）
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`：`TerminalCheckpointStore.swift`，必要时还有 `TerminalCheckpointAuthority.swift`、`TerminalSessionInputs.swift`、`TerminalSessionParserDriver.swift`、`TerminalSessionTypes.swift`、`TerminalSessionRestoration.swift`、`TerminalSessionCore.swift`
- `Packages/SwiftTerm/Sources/SwiftTerm/`：新建 `TerminalMouseEvent.swift`、`Terminal+MouseEncoding.swift`
- 对应测试：SSHMonCoreTests、SwiftTermTests
- 不碰 `App/**`。

## 验收
- 先写 RED 测试，覆盖 I-1 到 I-4 每一条，包括：撤权后 `attachIfDeferred` 拒绝；`.automatic` 与 deferred 走同一条启动路径；鼠标各模式的编码与旧 `encodeButton` / `sendEvent` 结果逐字节一致；登出时节点为空也能清空。
- SSHMonKit 与 SwiftTerm 全量测试通过（加 `timeout`，前台运行）；`scripts/check-unwired-hooks.sh` PASS。
- 报告写入 `docs/refactor/phase-2-evidence/p2-0506-pre.md`，列出改动文件、新增公开符号，以及 I-1 第 3 条的核查结论。
