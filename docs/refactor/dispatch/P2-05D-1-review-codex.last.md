**REJECT。** 除已知主窗口入口问题外，发现以下反例。行号相对 `App/macOS/`。

**P0**
- `Terminal/CommandPalette/TerminalCommandPaletteController.swift:82–93,295–305`、`Workbench/WorkbenchCommandRouter.swift:154–161`：A 选中远程服务器，B 在本机终端执行命令片段。B 没有远程 `activeSession`，回退到全局 `model.selectedID`，命令可能在 A 的远程服务器执行。
- `Workbench/WorkbenchCompanionDrawerView.swift:109–114,236–240`、`Workbench/Ecosystem/EcosystemWorkbenchStore.swift:221–245`：A、B 分别查看不同会话的时间线，最后一次刷新覆盖共享 `transcriptEntries`。A 展示并复制的可能是 B 的会话材料。

**P1**
- `Terminal/Session/AppModel+TerminalFeatures.swift:59–65,160–168`、`Workbench/WorkbenchCommandRouter.swift:22–26`：A 展示远程会话，B 当前为 key window。点击 A 的终端通知或审批入口，未传入所属工作台，路由会改写 B 的选中项。
- `Workbench/WorkbenchCompanionDrawerView.swift:174–176`、`App/AppModel+WorkspaceSessions.swift:319–320,364–369`：同主机不同终端共用 `.host(id)` SFTP，目录跟随读取全局活动终端。B 切换目录会影响 A 的文件面板。
- `SFTP/Views/SSHSFTPPane+InlinePromptsAndEditor.swift:300–301`、`SFTP/Session/SSHSFTPSession.swift:55–56`：同主机两窗共用编辑文档、草稿和上传冲突。A 关闭后，B 仍能看到 A 的编辑状态。
- `Workbench/WorkbenchRootView+Stage.swift:43–49`、`Workbench/Autopilot/AutopilotWorkbenchStore.swift:9–21`：两窗共用目标草稿、启动模式、目标选择及计划编辑状态，B 输入或清空目标会直接改变 A。
- `Workbench/WorkbenchM3Wiring.swift:255–268`、`Workbench/Ecosystem/EcosystemWorkbenchStore.swift:84–108,117–132,254–258`：沙盒和团队治理只拆了弹窗开关。B 打开沙盒会沿用 A 的路径并改写远程标志，切换治理栏目也会改变 A。
- `Workbench/Worktree/WorktreeManagerSheet.swift:91–97`、`Workbench/Worktree/WorktreeWorkbenchStore.swift:145–165`：待删除目标和强制确认勾选全局共享。A 勾选后，B 可直接确认或取消，关闭 A 也不清除该状态。
- `Workbench/Orchestration/OrchestrationWorkbenchStore.swift:259–285`：A 正在加载节点评分，B 打开编排面板递增共享 `refreshGeneration`，A 的结果被丢弃，只有 B 的窗口级 `rankedScores` 得到更新。
- `Workbench/Diff/DiffReviewStore.swift:52,311–318,338–346`：同仓库两窗分别缓存批注。A 删除批注后，B 仍能将已删除的批注作为待发送内容投递。
- `Workbench/SourceControl/SourceControlStore.swift:152–169,173–189`：同仓库两窗分别缓存暂存区。B 暂存新文件后，A 仍按旧列表提交，实际提交包含 B 新暂存的文件。
- `Workbench/WorkbenchRootView+Sidebar.swift:51–57`、`Workbench/WorkbenchStageResolution.swift:235–238`：两窗选中同一 Bot，A 归档或删除后只清除 A 的选择，B 保留失效 `selectedBotID`，舞台变空。

**P2**
- `Workbench/WorkbenchRootView+Stage.swift:140–144`、`Workbench/WorkbenchStageResolution.swift:240–252`、`App/AppModel+WorkbenchActions.swift:58–63`：Bot 分屏因窗口变窄而消失时未同步清空远程展示 ID。另一窗口关闭同一会话时，可能误判仍有展示者，跳过解绑。
- `App/ApplicationDelegate+MainMenu.swift:11`、`App/ApplicationDelegate.swift:16`：生产路由存在 `testingKeyWindow` 优先于真实 key window 的测试入口。只读且未查历史，无法认定为本卡新增。

**关窗核查**：`Workbench/WorkbenchWindowController.swift:246–256,278–290` 已处理常规远程和 SFTP 展示解绑，但上述共享面板状态仍会残留。未发现其他明确的兼容转发属性或新增豁免。以上为静态审查，未运行测试、git 或修改文件。