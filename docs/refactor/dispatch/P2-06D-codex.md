项目目标：AirTTY 是一个多设备终端产品。在 iPhone 和 iPad 上，用户要能可靠地找回、接回、改名、结束和忘记自己在各节点上的会话。行为和 Mac 用同一份能力判定（SSHMonCore 的 TerminalSessionDirectory），不误判为已结束，不自动新建会话，不出现假按钮。

你负责实现 **P2-06D：iOS 会话管理补全**。工作区：本目录，分支 refactor/p2-06d。

先读这些：
1. docs/refactor/cards/P2-0506D.plan.md 全文，重点是 C1–C15、§2 中 06D 那一行、§3、§4–5，以及「iOS 深链 / 通知」一条。
2. design/terminal-session-management/terminal-session-management.md，以顶部 12-22 的注为准。
3. docs/refactor/cards/P2-0506D-0.result.md：已合入的 Directory API。
4. docs/refactor/design/interaction-motion.md 和 .claude/skills/apple-design/SKILL.md。

范围（只做 06D）：
- 把 iOS 的能力判定迁到 TerminalSessionDirectory，删除 TerminalRecoveryPolicyModels 中被它取代的部分。
- 真实改名：调用 PTYSessionService.rename。
- 删除假的「撤销」，它实际是 terminate（C4）。
- 访客的「结束」：先核实 Go 允许访客结束自己开的会话。这是 D-0 复审遗留的前提，必须找到 Go 代码证据（文件:行）再开放；如果 Go 不允许，就不提供这个动作，并写进 result。
- 按 C8 分组。
- 按行保留「删除失败」的重试入口。
- 深链：去掉「找不到就新开」的回退，改为提示「找不到该会话」，并给出一个显式的「新建终端」。
- FleetSearchTabView 改走统一的恢复入口（C10）。
- 移除主机时删除存档（removeAll(accountID:serverID:)）。
- 修复「离线时看过历史，上线后接回，复用的 UUID 被拒」的问题（§4 P1）。
- Q2：未打开的行点「结束」= 结束进程并删除历史，删除失败时可以重试；「忘记」= 关闭本机标签并删除本机历史，宿主进程继续运行。
- 如果 MobileTerminalWorkspaceView 只被预览引用，就删除它。

不在范围内：Mac 侧（由 05D-2 负责，它可能改动 TerminalSessionDirectory 内部；你不要改 Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDirectory*.swift，需要改动时写进 result）、Go 路由、App/macOS/**。

交付：
- 先写失败测试，再修复通过（RED → GREEN），并给出行为对照表。
- 附 apple-design 五维自查（Critical/High 必须为 0）和 interaction-motion 检查。
- 用 iOS 模拟器截图，存到 docs/refactor/phase-2-evidence/P2-06D/，附体验清单。
- 结果写到 docs/refactor/cards/P2-06D.result.md，列出改了哪些文件和删了哪些符号（用 rg 确认零命中）。

规则：不运行 git、不读 .git；不读凭据和 ~/Library/Application Support/AirTTY；不改系统网络配置；不上传任何内容。只改本卡独占的文件。范围外的问题写进 result 的「BACKLOG 候选」，由 Claude 记录。节省额度：按需读取文件，不要通读整个仓库；推理强度保持 high，但不要反复自我复审。双轨门禁由 Claude 运行，你只跑与本卡相关的定向测试。

代码规则：
# agy 代码要求（每次派发必读）

目标：每张卡做完，代码比之前更简单、更统一。测试全绿不等于通过，Claude 会逐段读 diff。

## 0. 欢迎更好的做法
卡里的方案是起点，不是天花板。你读代码后如果发现**更简单、更统一**的设计（更少的概念、状态或路径，所有权更清楚），可以采用：
- 在报告开头用 3–5 行说明：卡的方案是什么、你的方案是什么、为什么更好、有什么代价；
- 仍须守住卡的唯一目标、用户可见行为、文件归属和下面第 1 节；若更好的做法需要改白名单外文件，写质询说明，由 Claude 决定是否扩大范围；
- 第 2 节列的是常见的补丁写法。若你认为某种写法在具体场景下确实是最好的设计，可以用，但必须在报告里单独说明理由，由 Claude 裁定；没有说明的一律按补丁退回。

## 1. 先找所有者，再写代码
- 每份状态只有一个所有者。改行为时改所有者，不在调用点加判断。
- 同一份数据不得存两份（Core 一份 + 视图一份、实例一份 + 全局表一份）。需要时向所有者请求。
- **结构性修复需要改白名单外的文件时：停下，在报告「质询」里写明需要改哪个文件、为什么，不要用变通手段绕过。** 绕过手段包括但不限于下面第 2 节。

## 2. 常见补丁写法（默认退回；确有理由按第 0 节说明）
- **绕过所有权**：Objective-C 关联对象（`objc_setAssociatedObject`）、进程级单例 / 全局注册表（`static let shared`、`static var` 缓存状态）、扩展里偷挂状态、反射、swizzle。
- **豁免与特例**：为单一场景新增的布尔参数 / 标志（`localReservation:`、`isMutatingX`、`isDispatchingX` 重入标志）、按环境变量或进程类型分支（`XCODE_RUNNING_FOR_PREVIEWS`、`isTesting`）、为测试开的生产分支。
- **事后对账**：`didSet` 监听 + 「正在修改」标志 + `reconcile…()` 修补另一份状态；自我回退的 `didSet`（应改为派生值）。
- **可选依赖 + 回退**：本应必需的依赖写成可选再 `?? 默认值`；新旧两条路径并存、兼容桥、过渡开关。
- **吞错**：`try?`、空 `catch`、把错误转成「空结果」。
- **暂态拼凑**：多个游标 / 标志组合出的中间状态（如 `.waiting`），用「一处捕获 + 一处校验」代替。
- **测试补丁**：靠 `Task.yield()` / `sleep` 证明顺序；断言实现细节而非用户可见行为；放宽断言让测试通过。

## 3. 必须做到
- 新统一实现 → 迁移全部调用方（含 Preview、Demo、测试）→ 删除旧实现，三步都做完；报告列出删除符号与 `rg` 零命中命令。
- 先 RED 后 GREEN：新增用例先在当前代码上失败（记录输出），覆盖卡中列出的反例。
- 单个 Swift 文件 ≤ 500 行（SwiftUI 视图目标 ≤ 350）；新增大块逻辑拆独立文件。
- 零假按钮；不改系统网络配置；不上传云端；不读 `.git`、不运行 git、不 commit；不拆卡、不开 `/swarm`、不启子代理。

## 4. 报告必须包含
改动文件清单 · 删除符号 + `rg` 命令 · RED/GREEN 命令与结果摘要 · **自查：逐条确认第 2 节无命中**（列出你检查过的模式）· 质询 / 未完成项。


## 迁移、确认与加锁的硬规则（Claude 2026-12-22，Wave 1 四路重复出现后补充）
1. **行为对照表**：迁移旧文件的卡，必须在报告里逐条列出 HEAD 旧文件中所有用户可见的行为，每条对应到「新位置（文件:行）+ 覆盖它的测试」，或者写明「经 Claude 裁定删除」。有对不上的就不能交付。缺后端时先补后端，不能删用户正在用的功能。
2. **确认绑定目标**：用户确认类动作（多行粘贴、批注 / Review 投递、结束进程），**在弹出确认框时**从 Core 取得目标（`writeTarget` / `currentAttachmentIdentity`）并保存在确认状态里；确认后带着这个目标调用 Core（`deliver(_:to:)` / `forget(terminating:true, expecting:)`）。目标已变时如实提示「会话已变化，未执行」。不能在确认回调里再去读取「当前」目标。

3. **锁内不调用外部代码**（Claude 2026-12-23，渲染授权锁 ABBA 死锁导致 App 假死后补充）：我们自己的锁（`OSAllocatedUnfairLock`、`NSLock`、`withLock` 等）的锁体内，只允许读写自身状态。不得调用 Metal、QuartzCore、AppKit、UIKit 的 API，包括 `addPresentedHandler`、`present`、`superlayer` 以及图层属性；也不得调用回调、闭包或观察者通知。必须在锁内完成的「最后一步交接」（例如 `commandBuffer.commit()`）要在代码注释中写明理由，并且保证：会被框架回调线程读取的状态，读取时不等待这把锁。报告里要列出新增或修改的每个锁体及其内容。

## 不得擅自上传或下载大文件（用户 2026-12-22）
以下操作一律不得执行：下载模拟器运行时（`xcodebuild -downloadPlatform`、`simctl runtime add`）、新建模拟器设备、下载工具链或大型依赖、上传任何文件到外部服务。如果确实需要，停下来，在报告的「质询」里写明要传什么、大约多大、为什么需要，由 Claude 问过用户后再定。
