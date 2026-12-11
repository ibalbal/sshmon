你是 Codex，执行 AirTTY 重构任务 **P1-05 5e-r：凭据保存统一与请求来源显式化（5e 阶段二的唯一一轮返工）**。

**执行方说明**
- 工作区里是 5e 阶段二尚未提交的改动。Claude 已经审查过，结论是功能达成、架构需要返工。请在这批改动上继续修改，不要回退。不要 commit。
- 先读 `docs/refactor/cards/P1-05.progress.md` 中的「Claude 审查 5e 阶段二」。本卡只处理其中列出的问题，不扩大范围。
- 获准修改 `App/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`，以及 `mesh/sshcore` 与 `mesh/connsvc` 中和「部署公钥」相关的代码与测试（只用于第 5 项）。不得修改 P1-00。
- 磁盘空间有限：构建只能放在 `.build/p1-05e2*` 和 `.build/spm-sshmonkit` 里，用完的 xcresult 要删掉。

## 1 · 统一保存凭据（P1-1、P1-2、P1-4）
- 在 `SSHMonCore` 中定义类型化的凭据引用 `AirTTYCredentialRef`，取值为 `.server(UUID)` 或 `.jump(UUID)`。由 App 在构建 `AirTTYTarget` 时确定，可以作为 target 或跳板配置的字段，也可以作为 presenter `Item` 的字段，你来选，并说明理由。凭据引用不能在事后从 target 反推，也不能解析字符串。
- 每个平台只实现一个 `AirTTYCredentialStore`，接口为 `isAvailable` 和 `save(password:for:)`。macOS 直装版、MAS、iOS 各一个实现，或者共用一个实现。
- 两条保存路径都必须走这一个接口：提示框里勾选「记住」的路径，以及 macOS 服务器编辑表单提交的路径。
- 删除以下内容：`AirTTYPromptKeychain` 中反推 `SSHConnectionConfiguration` 的代码（`serverConfiguration`、`jumpConfiguration`、`method`）；`AirTTYConnectionPresentation.rememberSubmittedPassword`；所有按 `"jump:"` 前缀解析的代码；通过读取哨兵 reference 来探测钥匙串是否可用的代码。
- 保存时机不变：只有收到对应会话的 `state=connected` 后才保存（`passwordConfirmation`）。

## 2 · 删除钥匙串的兼容分支（P1-3）
- 删除 `allowLegacy` 和读取空摘要旧条目的分支，删除 `saveServerSecrets(preservePassword:)` 标志参数。
- 端点绑定（`AirTTYPasswordEndpoint`）：要么在 `AirTTYCredentialStore` 中两端统一实现，要么整体删除，二选一，并在结果中说明理由。Claude 的倾向是**整体删除**：凭据引用已经把密码绑定到某台主机，用户修改主机地址属于主动编辑，编辑时由编辑器负责清除密码。

## 3 · 请求来源改为显式传入
- 删除 `AirTTYConnectionRequestContext.current` 这个 `@TaskLocal` 及其 `.background` 默认值，以及 `AirTTYTerminalAttachment.init` 的 `= .current` 默认参数。
- 所有会发起认证的 `ConnectionClient` 入口改为显式接收 `AirTTYConnectionRequestContext`，不提供默认值，包括：开终端、开 SFTP、开 exec/monitor、测试连接、部署公钥、同步转发。漏传时编译不通过。
- 删除 `AirTTYPromptPresenter.update(_:sources:)` 中的 `sources` 参数。测试和夹具改为通过 `promptRequests` 提供来源。
- 结果中列出每个调用点及其来源（前台或后台），和阶段二的归类逐项对照。

## 4 · 正式代码不再引用原型命名
- 正式代码引用的原型类型（`AirTTYAuthenticationPrototype`、`AirTTYPrototypeConnectionState`、`AirTTYPrototypeTypography`、`AirTTYFingerprintComparisonLayout` 等）全部改为正式名称，移出 `Prototypes/`，放到 `App/Shared/ConnectionPrompts/`。`Prototypes/` 中只保留夹具、图库和导出脚本，它们改为引用正式视图。正式视图不再接收原型用的 `language` 参数，直接使用系统语言。
- 导出脚本仍要能重新生成全部原型 PNG，抽查 4 张，确认与 `docs/refactor/design/conn-prompts/` 中现有图片一致。

## 5 · Go：部署公钥只获取一次连接（P2）
- 在 sshcore 中提供基于已租用 `PooledClient` 的部署函数，`connsvc` 获取一次连接后，用它完成路由观测和部署。公钥只校验一次。删除重复的 Acquire。D1 的测试必须继续通过。

## 6 · 核对
- C1 的 iPhone 密码截图中，「记住」开关显示为灰色，下方却是普通的保存说明。请核对开关的真实状态：钥匙串可用时，开关可以操作；不可用时，开关置灰，并显示 `prompt.keychainUnavailable`。重新截图。

## 硬性要求
- Swift 文件不超过 500 行，Swift 6 严格并发，不新增依赖，不 commit，不修改 P1-00。必须由事件驱动，不得轮询，不得用默认值兜底，不得用 `try?` 吞掉决定结局的错误。
- 下面的扫描必须零命中，不得通过改名或包一层来绕过：
  ```
  rg -n 'allowLegacy|preservePassword|rememberSubmittedPassword|"jump:"|@TaskLocal|sources:' App Packages --type swift
  rg -n 'Prototype' App/macOS App/iOS App/Shared --type swift --glob '!**/Prototypes/**'
  ```
  如果某处命中确属无关代码，逐条列出原因。

## 验收（更新 `P1-05.progress.md` 中「5e 阶段二（Codex）」一节，追加「5e-r」小节）
1. 改动和删除的文件与符号；对第 2 项的选择及理由。
2. 调用点来源对照表。
3. 运行以下命令并给出结果：`./scripts/test-all.sh`（带 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures`）全绿；`cd mesh && go vet ./... && go test ./...`；D1 测试加 `-race` 跑 20 次；附上扫描输出。
4. 重新跑一遍 C1 端到端（macOS 直装版和 iPhone 模拟器），并验证保存行为：勾选「记住」后重连不再询问密码；不勾选时下次仍会询问。
5. 质询（如有）。
