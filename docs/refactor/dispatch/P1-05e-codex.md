你是 Codex，执行 AirTTY 重构任务 **P1-05 5e：认证提示与拒绝界面**。

本卡分两个阶段，**本次只执行阶段一（原型）**。PLAN §5.3 规定，原型经 Claude 和用户批准之前不得接线。阶段一交付后停下来，等待批准。阶段二会另行通知，届时沿用本卡。

**执行方说明**
- 阶段一获准修改：
  - `App/macOS/**/Prototypes/`、`App/iOS/**/Prototypes/`，或者对应页面目录下的原型文件（原型批准后直接成为正式实现，不重写）；
  - `App/Shared/**`；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Connection/` 下新增的提示展示模型（只写模型和假数据，不接线）；
  - `App/Tests/**`、`Packages/SSHMonKit/Tests/**`（快照测试、模型测试）；
  - `docs/refactor/design/conn-prompts/**`。
- 不得修改 `mesh/**`、`Packages/SwiftTerm/**`、P1-00，也不得改现有的连接、终端、SFTP、Fleet 接线代码。
- HEAD 为 5d 提交之后，工作区干净。不要 commit。
- 设计与审查遵循 `.claude/skills/apple-design/SKILL.md`，以及 PLAN §5.2 的设计主张。

## 先读
1. `AGENTS.md`；`docs/refactor/PLAN.md` §5（尤其是 5.2 的「灵魂」和 5.3 的产出流程）。
2. `docs/refactor/cards/P1-05.md` 的 5e 节。
3. `docs/refactor/cards/P1-00-interface.md`：
   - §8 Q3（提示字段）、Q12（信任语义，含 `revoked`）；
   - §10 Q36（五类拒绝原因 `DenyReason`）、Q40（重连期间输入排队；续上原会话才发出，换成新会话时丢弃并提示）、Q41（流的结局随流送达）、Q44（netd 断开后自动续上）、Q47（每台主机一条 SSH 连接）。
4. 模型：`AirTTYPrompt`、`AirTTYPromptKind`（`hostKeyUnknown`、`hostKeyChanged`、`password`、`passphrase`、`oneTimeCode`、`challenge`、`externalSign`）、`AirTTYPromptAnswer`（含 `remember`、`answers`、`reason`）、`ConnectionEventStore.prompts`、`AirTTYConnError` 的 `reason`。

## 产品硬规则（原型必须体现）
1. **每台主机最多认证一次。** 同一台主机上的终端、SFTP、Fleet 监控、端口转发共用一条 SSH 连接（Q47），所以一台主机只会弹出一次认证。提示的标题和说明以**主机**为主体（例如「连接 deploy@prod-1」），不得写成「打开 SFTP 需要密码」这种以功能为主体的文案。内部的连接、通道对用户不可见。
2. **一次只处理一个提示。** 多台主机同时需要认证时排队，界面要让用户知道「还有 N 个在等」。
3. **一眼知道谁需要我**（PLAN 5.2 第 2 条）：提示由后台功能触发时（例如 Fleet 在后台采集），不得突然抢走焦点或打断正在输入的终端。请设计「需要你」的提示方式，让用户在合适的时机处理。由用户当前操作触发的提示（例如刚点了连接），可以直接弹出。
4. **快照替换掉的提示要自动关闭**（例如另一端已经回答了，或者连接已经放弃）。界面上不能留下一个点了也没用的对话框。
5. 不支持的选项保留、置灰，并写明原因，不隐藏。

## 阶段一：交付内容

### A. 流程与操作说明
写在 `docs/refactor/design/conn-prompts/FLOW.md`，覆盖：
- 用户目标、入口、主路径，以及空、加载、错误、离线状态；
- 提示从哪里出现：macOS 是窗口 sheet、独立面板，还是「需要你」标记加点开处理；iPhone 是 sheet 还是其他方式。给出你的方案和理由，并与 PLAN 5.2 对照；
- 键盘与手势（macOS 回车确认、Esc 取消；iPhone 键盘的「下一项」和「完成」）；
- 「记住」选项的语义：密码记住后存入钥匙串；接受指纹后写入信任库。何时显示、默认是否勾选，都要说明；
- 全部中英文案。

### B. SwiftUI 原型（假数据，不接后端）
每个场景都做 macOS 和 iPhone 两套，各导出 **浅色/深色 × 默认字号/大字号** 四张 PNG，放到 `docs/refactor/design/conn-prompts/<场景>/`。

1. **主机指纹**
   - 首次确认（`hostKeyUnknown`）：显示算法和指纹。选项为「信任并连接」和「取消」。
   - 指纹变化（`hostKeyChanged`）：同时显示旧指纹和新指纹，并给出明确的风险提示。替换操作需要用户刻意确认，不能和普通确认长得一样。
   - 已吊销（`revoked`）：只能取消，并说明原因。
   - 经跳板时（`jumpHop` 非空）：说明是第几跳、哪台跳板机。
2. **凭据**
   - 密码（`password`）、密钥口令（`passphrase`）、一次性验证码（`oneTimeCode`）；
   - 键盘交互（`challenge`）：多个问题，`echo` 为 false 的问题要遮挡输入；
   - 外部签名（`externalSign`）：例如需要在安全密钥或 Secure Enclave 上确认。提示用户去设备上操作，没有输入框。
3. **排队**：两三台主机同时等待认证时的样子，以及后台触发时的「需要你」提示。
4. **拒绝**（Q36 的五类：`notPermitted`、`revoked`、`expired`、`deviceRemoved`、`unidentified`）
   - 开流时被拒：弹窗；
   - 途中被拒：终端、SFTP、Fleet 里的横幅。横幅出现后禁止输入，不自动重试，并说明用户接下来能做什么。
5. **重连**
   - 「正在重新连接」状态，包括输入排队的标记（Q40）；
   - 重连后换成了新会话时，提示「断线期间输入的内容未发送」；
   - 认证失败（`authFailed`）、需要交互但当前不能交互（`authRequired`）时的错误显示。

### C. 展示模型（只写模型，不接线）
- 在 `SSHMonCore` 写一个与平台无关的提示展示模型，例如 `AirTTYPromptPresenter`。输入是 `ConnectionEventStore` 的状态，输出是「当前要处理的提示、排队数量、每个提示的来源（前台还是后台）」。原型用它驱动假数据，阶段二直接接真实数据。
- 包测试（确定性，由事件驱动）：
  - 按顺序出队；
  - 快照替换掉的提示会自动移除；
  - 链路重连后（新的 epoch），旧提示被清除；
  - 同一主机的多个功能只产生一个提示。

### D. 设计自查
- 按 apple-design-skill 的五个维度自查，Critical 和 High 必须为 0。报告写进 `FLOW.md` 末尾。
- 对照 PLAN 5.2 的七条主张，逐条说明原型怎样体现，或者为什么与这条无关。

### 阶段一验收
- `FLOW.md`、全部 PNG、展示模型和测试。
- Swift 包全量通过；macOS 直装和 iOS 构建通过（原型代码要能编译）。
- 写进 `docs/refactor/cards/P1-05.progress.md` 的「5e 阶段一（Codex）」一节，并附 PNG 目录索引。
- 「质询」：需要用户决定的设计选择。

## 阶段二（批准后执行，现在不要做）
供了解全貌，届时会另行通知：
- 原型接上真实数据，成为正式实现：macOS 直装、MAS、iOS 三端都接上同一个 `AirTTYPromptPresenter`，回答通过 `ConnectionClient.respond(promptID:_:)` 发出。
- 删除 5d 的过渡开关：`ConnectionClient(allowsInteractiveAuthentication:)` 和 `AirTTYTerminalAttachment(interactive:)`，所有入口都按交互请求（BACKLOG）。
- `AirTTYConnError.errorDescription` 中写死的中英文案改用包内本地化资源（BACKLOG）。
- 真实 App 截图与原型快照并排放进证据目录，再做一次设计自查。

## 硬性要求
- Swift 文件不超过 500 行，Swift 6 严格并发，iOS 最低版本 17，不新增第三方依赖。
- 原型只用假数据，不得调用任何连接服务的接口。
- 展示模型由事件驱动：不得轮询、用 `Task.sleep` 等待、计数重试，也不得使用一次性标志。
