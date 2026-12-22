# P2-05C-D 返工 1 · agy

先完整读 `docs/refactor/cards/AGY-CODE-RULES.md`，全程遵守。

- 工作区：`/Users/y/data/ios/sshmon-wt/p2-05c-d`，在现有未提交 diff 上继续改。
- 旧代码参照：`.parity-head/App/macOS/`。
- 不要运行 git，也不要读 `.git`。禁止大文件上传或下载。

**背景**：Codex 审查给出 REJECT，Claude 已逐条读代码核实。本卡只做下面 A–F 六项。这是本卡唯一一轮返工，每项都要从结构上修，不要在调用点补检查。

## A. 结束进程必须有用户看过的确认（同类问题第二次出现，按结构修）
现状有多条路径会不经确认就结束活跃进程：
- `TerminalSplitContainer.closePane`（`:326`）→ `stopSinglePane`（`SSHTerminalSession+Lifecycle.swift:153`）会在执行时才取身份，并调用 `close(expecting:)`。调用方包括 `WorkbenchCommandRouter.swift:372`、`WorkbenchTopBar+Menus.swift:138`、`TerminalTopToolbar+Menus.swift:134`。
- `requestCloseRemoteTab`（`AppModel+TerminalTabLifecycle.swift:24`）和 `requestCloseSplitPane`（`SSHTerminalSession+SplitPanes.swift:311`）在窗口为 nil 或不可见时，会跳过确认直接结束进程。
- `closeWorkbenchRemoteTab`（`AppModel+WorkbenchActions.swift:317`）只剩测试在调用，而且会在执行时取身份并直接结束进程。

**要求（结构性）：**
1. 引入**唯一**的 Mac 确认呈现者，例如 `MacTerminalCloseConfirmation`。只有它在弹出 NSAlert 时生成「已确认的结束请求」，这个值携带弹出时取得的 `TerminalAttachmentIdentity`。`close(expecting:)` 和 `forget(.terminating(expecting:))` 在 App 层只能凭这个值调用；其他代码拿不到构造它的途径。
2. 没有用户确认的拆除，一律走 `detach()`。这包括 `stop()` / `stopSinglePane()`、退出 App、窗口关闭、程序内部清理。按 `P2-05C.plan.md` 第 165–169 行的表格：⌘Q 和关闭窗口都是分离，不结束进程。
3. 找不到可见窗口时，不结束进程：可以选用 key window / main window 来弹确认，都没有就什么也不做。
4. 删除 `closeWorkbenchRemoteTab`，删除会结束进程的同步 `closePane`。所有关闭分屏的入口（菜单、工具栏、命令路由、⌘W）统一走 `requestCloseSplitPane`。
5. 报告里列出全仓库 `close(expecting:` 和 `.terminating(expecting:` 的每一个 App 层调用点，并写明每个调用点的确认来源。

## B. 副窗口的 Diff / CI 批注不得投递到主窗口的会话
`WorkbenchM3Wiring.swift:318–341` 的 `captureActiveWorkbenchWriteTarget()` 固定读取主窗口的 `workbenchState` 和 `activeWorkbenchRemoteSessionID`。改为从**发起操作的那个窗口**的 `WorkbenchState` 取目标，由调用方传入，不要有默认值。所有调用方（Diff、SourceControl、CI、Bot）一起改。补一条测试：两个工作台窗口各自选中不同的会话，从副窗口提交批注，只有副窗口的会话收到内容。

## C. 重试删除只针对删除失败的那个窗格
`AppModel+WorkspaceSessions.swift:203–207` 的 `onRetryForgetRequested` 会调用整个标签的 `forgetRemoteTabConfirmed`，可能删掉其他窗格的历史。改为：重试只调用**删除失败的那个窗格自己的 Core** 的 `forget(.historyOnly)`，因为删除的唯一所有者就是它。不要重新扫描存档目录，因为目录会隐藏待删除的项。补测试：分屏 B 删除失败后点重试，A 窗格的历史仍然在。

## D. 冷恢复：触发时机、多窗口与跨服分屏
1. `performSilentColdRestoreIfAuthorized` 现在只在 `AppModel+PanelsAndAppearance.swift:59` 启动时尝试一次。真实启动时 daemon 往往还没登录完，于是什么都不恢复。改为由 `observeMeshStatus` 里 `trustedIdentityProvider.sync` 给出的「账号变为已验证」转换来触发，每次账号激活恢复一次（参考 iOS 的 `activateVerifiedAccount`）。删除启动时的那次调用。补测试：先给未登录状态，再给登录状态，此时恢复才发生；同一个账号重复推送状态，不会重复恢复。
2. 多窗口：清单中的每个窗口都要按 `kind` 和 `frameString` 重建，包括独立的工作区窗口和副工作台窗口，而不是把所有标签都塞进主工作台。保存时每个窗口各自写入自己的标签和选中状态。补测试，覆盖两个窗口的保存、恢复往返。
3. 跨服分屏恢复：`makeCompanionSplitSession`（`SSHTerminalSession+SplitPanes.swift:139`）在 `explicitID != nil` 时绕过了 `crossServerSessionFactory`，沿用主窗格的身份提供器。新建和恢复要走**同一个工厂**，`explicitID` 作为工厂的参数传进去。补测试：跨服分屏的合法存档能恢复出画面。

## E. 删除孤儿 PTY 自动接回
`MacTerminalColdRestoreCoordinator.swift:215–260` 会把没有存档、也不在布局里的存活 PTY 自动开成标签。删掉这段：
- 用户主动「分离」的会话，重启后不应自动弹回；
- 冷恢复只依据当前账号的布局和存档，账号隔离由结构保证。

后台会话列表由 05D 实现，本卡不做。相关测试同步删除或改写，并在报告的行为对照表里注明。

## F. 不做
- `DirectoryTracker` 的 cd 目录跟随在共享内核里，已转入 BACKLOG。
- 其他范围外的问题写进报告的「质询」一节。

## 验收
- 每项都先 RED，后 GREEN，在报告里记录。
- 双轨门禁 `./scripts/test-all.sh --track direct` 和 `--track mas` 都要 PASS，并在报告中给出 summary 路径。
- 门禁或构建耗时较长时，用 `sleep 60` 循环等待，不要提前退出。每次只执行一条简单命令（不要用管道、`&&` 或 `;`），输出写到 `.build/` 下的文件里。
- 在 `docs/refactor/phase-2-evidence/p2-05c-d.md` 末尾追加「返工 1」一节，写明：改了哪些文件、删了哪些符号、A.5 调用点清单、RED/GREEN 记录、门禁路径。
