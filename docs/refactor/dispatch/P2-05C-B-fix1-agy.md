## 05C-B · 返工 1（agy，worktree `sshmon-wt/p2-05c-b`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不要读 `.git`，不要运行 git。HEAD 的旧文件放在 `.parity-head/` 下，对照时读这些文件。

Codex 审出 1 个 P0、6 个 P1。Claude 核实了 P0（读了 netd `agent_local_pty_control.go:95–115`，确认它没有注入 `AIRTTY_WORKSPACE_ROOT`），其余各项与旧代码对照后也都成立，全部采纳。

### 新增要求：行为对照表
把 HEAD 中本块负责的旧文件（`LocalPTYSession`、`LocalPTYProcessTransport`、`LocalPTYMasterIO`、`WorkbenchLocalTerminalPane`、`AppModel+WorkbenchSessions` 的本机部分）里所有用户可见的行为逐条列出。每一行写明「新位置（文件:行）+ 覆盖它的测试」，或者「经 Claude 裁定删除」。有一行对不上就不能交付。

### P0 · 越界写入审批失效
`AppModel+WorkbenchSessions.swift:102–110` 不再设置 `AIRTTY_WORKSPACE_ROOT`。netd 注入 hook 时也不设置这个变量，结果 Tier C「写到工作区以外需要审批」（`mesh/agent/policy.go:385`）不再生效。
- 修法：App 在创建请求的 `env` 里带上 `AIRTTY_WORKSPACE_ROOT = resolveWorkingDirectory(session.directory)`。这个值不是秘密，可以经过 App。
- 测试：创建请求的 env 中包含工作区根目录；重开时同样包含。

### P1
1. **已执行并退出的会话被报成「不存在」**（`AirTTYLocalPTYSessionController.swift:240–250`）
   - 现状：会话已经执行完并退出，却被报告为不存在，引导用户重试，可能导致命令被执行两次。
   - 修法：报告真实结果「已退出（退出码）」，不提示重试。
2. **创建中或结果未知时关闭标签**（`:292–297`）
   - 现状：直接返回 `.forgotten`，后台可能留下进程，用户也失去核对的入口。
   - 修法：返回「未确认」，保留标签，并在标签上给出「在后台会话列表核对」的提示。
3. **无存档路径的关闭判定**（`:306–315`）
   - 现状：普通 shell 未确认退出就被判为成功，而且读的是易变的 `lastCloseOutcome`。
   - 修法：用 `close()` / `forget()` 的返回值判定，只有宿主确认退出才算成功，符合 §13.8.2。不能读 `lastCloseOutcome`。
4. **重开时 Hook UUID 换了**（`LocalPTYSession.swift:239–241`）
   - 现状：重开后 Hook UUID 变了，窗格仍用旧 ID，Broker 审批和 Bot 事件对不上（`WorkbenchBrokerCoordinator.swift:189–207`）。
   - 修法：窗格 ID 和 Hook 会话 ID 在重开时保持一致，同一个 ID 只有一个所有者。
5. **新建连接失败只显示空白终端**（`WorkbenchLocalTerminalPane.swift:116–134`）
   - 修法：给出错误横幅和「重试」按钮，文案使用报告中已有的那组。
6. **`onOutputChunk` 不再被调用**（`LocalPTYSession.swift:361–371`）
   - 现状：本机 Agent / Bot 的被动配额更新中断。
   - 修法：从 Core 的输出事件中接入，不另建一份副本。

每项都先写失败测试再修复。跑本块测试（含真实 netd 的 E2E）和 `scripts/check-unwired-hooks.sh`。在报告末尾追加「返工 1」和行为对照表，然后停止。
