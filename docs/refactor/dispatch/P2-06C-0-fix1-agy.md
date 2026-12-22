## 06C-0 · 返工 1（agy，worktree `sshmon-wt/p2-06c`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill/pkill，不要读 `.git`，不要运行 git。

Codex 审出 7 个 P1，Claude 核实后全部采纳。它们都属于同一类问题：契约不足以迁移现有功能，或者把本该由 Core 持有的状态推给了控制器去推导。

**状态由 Core 唯一持有（只改 SSHMonCore 的以下文件）**
- 只能改 `TerminalSessionLifecycle.swift`、`TerminalSessionCore.swift`、`TerminalSessionEventHandler.swift`。**不要改** `TerminalSessionTypes.swift`、`TerminalSessionInputs.swift`、SwiftTerm 的 `Terminal.swift`：05C-0 返工正在改这三个文件。
1. Core 公开只读的 `isAwaitingDeferredAttach`。控制器不能再用「模式 + link」推导：存档损坏回退时也会暂存许可，那样推导会出错。
2. Core 公开只读的 `hostedPTYSessionID`：第一次拿到托管 PTY 的 ID 后就一直保持，断线、重连期间都不清空，作为恢复去重的唯一身份来源。控制器协议里的 `ptySessionID` 改为直接投影它，不再用 `link` 推导。
3. 两项都要有测试：存档损坏回退仍会暂存许可，`isAwaitingDeferredAttach == true`；断线后 `hostedPTYSessionID` 不变。

**补齐迁移现有功能所需的契约（App / SwiftTerm iOS 契约文件）**

4. 宿主焦点：查询、请求、释放焦点的能力（对照 `MobileFullScreenTerminalView.swift:27–76`）。
5. 搜索、快照、指令库快捷键，需要一个从 B 到 C 的展示事件出口。搜索导航的 generation 由一个地方唯一持有：06C-B 控制器转发 Core 的搜索结果，视图只把它透传出去。
6. 自定义指令：下发指令列表，加选中回调；保留现有的变量模板和自动执行语义（`MobileTerminalSessionController+BridgeAndPreview.swift:144–157`）。
7. 锁定历史滚屏的动作（对照 `TerminalTabStrip.swift:208`），调用 Core 的 scroll API。
8. 对「未打开、仍在托管且有存档」的会话：提供「只删除历史、保留进程」的入口。实现方式用 pre 卡 I-1 已定的路径：`.historyOnly` Core 加 `forget(terminating: false)`。

每个新成员都写明唯一实现方和调用的 Core API；测试替身要能实现全部协议。全量跑 SSHMonKit、SwiftTerm、iOS 构建，以及 `scripts/check-unwired-hooks.sh`。在报告末尾追加「返工 1」，然后停止。
