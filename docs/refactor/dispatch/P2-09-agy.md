你是 AirTTY 重构执行代理（agy），在**独立 worktree `/Users/y/data/ios/sshmon-wt/p2-09`**（分支 `refactor/p2-09`）执行 **P2-09 连接目标与凭据拆分**。只在该 worktree 内改文件；主工作区只读。

规格：执行卡 `docs/refactor/cards/P2-09.md`；唯一接口依据 `docs/refactor/cards/P2-11-interface.md` B 部分（已冻结）。P2-02b-1a 已合入（Connection 层有序事件、`start(_ intent:)`、attachment 新结构），P2-11 已合入。

**第 0 步（先做，写进 `cards/P2-09.progress.md`）**：卡写于 2b-1a 合入之前。逐条对照已合入代码（`AirTTYTerminalAttachment*.swift`、`ConnectionService.swift`、`ConnectionClient.swift`、`FakeConnectionService.swift`、App 两处终端驱动、`mesh/connsvc/**`、`mesh/conn/**`），列出卡中引用已变化的位置和你的对应落点。若发现卡与冻结契约 B 部分冲突、或需要新增 wire 格式 / 能力 / 错误码，写进结果「质询」并停在该项，不要自行决定。

并行注意：同一时间 2b-1b-i 在另一个 worktree 改 `SSHMonCore/Terminal/**`、`Testing/FakeTerminalPTYTransport.swift`、`Packages/SSHMonKit/Package.swift`、SwiftTerm；本卡不得修改这些文件。

验收：卡中「验收」全部项 + 删除旧路径并逐个列出；`./scripts/test-all.sh`（direct）须 PASS；结果写 `docs/refactor/cards/P2-09.result.md`，证据 `docs/refactor/phase-2-evidence/p2-09-*`。按 AGENTS.md 规则：不打补丁、不留新旧并存、零假按钮、不改页面布局、绝不修改系统网络配置。

执行约束（节省配额）：只用 Gemini 4 Neon (XHigh)；**不要 monitor 子 agent**，最多 2 个子 agent（Go 一个、Swift 一个，共享类型由主 agent 先写），不 commit、不 push；构建目录 `.build/p2-09*`；遇系统弹窗或锁屏只记录不等待。
