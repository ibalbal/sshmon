# P2-05C-D 收尾 fix2 · agy（以删减、简化为主）

先完整读 `docs/refactor/cards/AGY-CODE-RULES.md`，全程遵守。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-05c-d`，在现有未提交 diff 上继续改。
- 不要运行 git，不要读 `.git`。禁止大文件上传或下载。

**背景**：返工 1 复审后，Codex 又报了 5 条，Claude 已核实。其中两条根子相同，这次**不做逐条补丁**，按下面的模型改。本卡是 05C-D 的最后一轮。

## 1. 投递目标只能是「发起窗口正在显示的会话」，删除所有回退
**现状**：
- `captureActiveWorkbenchWriteTarget(in:)`（`WorkbenchM3Wiring.swift:330`）：选中的 Bot 还没有终端时，会继续往下解析到节点会话。
- `activeWorkbenchLocalSessionID(in:)`（`AppModel+Workbench.swift:148`）：选中项不存在时，会回退到 `localSessions.first`。
- `targetState` 参数有默认值 `nil`，此时回退到主窗口状态。

**要求**：
- 解析规则改为：这个窗口当前在舞台上显示什么，就解析到什么。
  - 显示 Bot 舞台、但没有终端：返回 nil，调用方提示「没有可投递的终端」。
  - 显示本机或远端会话：只返回那个会话。
  - 选中的会话已不存在：返回 nil。
- 删除 `?? shared.localSessions.first`、`?? bot.sessionIDs.first` 这类「取第一个」的回退。前提是它们只用于解析投递目标；如果同一个函数也用于「选中哪个会话显示」，就把两件事拆成两个函数，投递那一个不得回退。
- `in targetState: WorkbenchState? = nil` 去掉默认值，所有调用方都显式传入状态。
- 全仓库 grep 一遍 `writeTarget` 的捕获点，在报告里列出每一处及其来源窗口。
- **测试**：
  - 副窗口显示一个尚无终端的 Bot，提交批注：任何会话都收不到内容；
  - 主窗口选中的会话被关闭后提交批注：返回 nil，没有会话收到内容。

## 2. 多窗口布局：工作台窗口只保存位置和选中项
**现状**：`persistWorkspaceLayoutManifest` 里的 `claimedBySecondary` 和 `secondaryRecords`（`AppModel+TerminalColdRestore.swift:300–340`）在给副工作台窗口分配标签。可是工作台窗口本来就不拥有标签：所有工作台窗口共享同一份会话列表，每个窗口只有各自的选中项。

**模型**：
- 工作台窗口（主窗口和副窗口一样）：只记录 `windowID`、`kind`、`frameString`、`selectedNodeID`、`selectedTabID`，不带 tabs。
- 工作台的标签集合，在清单里作为 App 级的一份列表单独保存，不属于任何窗口。
- 独立工作区窗口（`workspaceWindows`）确实拥有自己的 `openTabs`，照旧按窗口保存。
- 恢复时：先恢复 App 级标签集合；再重建每个窗口，并应用它的选中项，选中项不存在就保持 nil。

**要求**：
- 删除 `claimedBySecondary`、给副窗口分配 tab 的逻辑，以及「主窗口为空时把副窗口拼进主记录」的分支。
- 清单 schema 版本加 1，旧版清单直接忽略（项目尚未发布，不做迁移）。
- **测试**：主窗口关闭后再退出，重启后副窗口的位置和选中项都正确；两个工作台窗口各自选中不同标签，往返一次后不串。

## 3. 关闭整个标签时，每个窗格各自结算
`closeRemoteTabConfirmed`（`AppModel+TerminalTabLifecycle.swift:44–66`）：A 窗格删除成功、B 窗格失败时，A 仍留在标签里。改为：每个窗格一结算为 `.forgotten`，就立刻从分屏中移除；只留下失败的窗格，并在它上面显示重试；最后一个窗格移除后，标签随之消失。可以复用 `removeForgottenPane`。

**测试**：A 删除成功、B 删除失败后，标签里只剩 B；重试 B 成功后，标签消失。

## 4. 关闭窗口时存档
`WorkbenchWindowController.swift:216–227` 和 `WorkspaceWindowController+Actions.swift:340–356` 在普通关窗时只清理呈现状态。按 `P2-05C.plan.md` 第 168 行：关窗时，对该窗口显示的每个会话调用 `await saveCheckpoint()`，并解绑 Surface；会话保持后台运行，不 detach，也不结束进程。

**测试**：关窗后存档的 streamOffset 已更新到最新。

## 不做
- 副窗口新建本机终端时会改写主窗口的 `selectedSessionID`。这是旧代码就有的问题，已转入 BACKLOG，留到 05D 拆分窗口和会话注册表时处理。

## 验收
- 每项先 RED，后 GREEN。
- 双轨门禁 `./scripts/test-all.sh --track direct` 和 `--track mas` 都要 PASS。用 `caffeinate -u -d -i` 包住门禁命令，保证显示器常亮。
- 长任务用 `sleep 60` 循环等待，不要提前退出。每次只执行一条简单命令（不要用管道、`&&` 或 `;`），输出写到 `.build/` 下的文件里。
- 在 `p2-05c-d.md` 末尾追加「收尾 fix2」一节，写明：改了哪些文件、删了哪些符号、writeTarget 捕获点清单、RED/GREEN 记录、门禁路径。
