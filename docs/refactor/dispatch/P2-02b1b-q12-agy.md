你是 AirTTY 重构执行代理（agy）。任务：**P2-02b-1b-i 质询收尾（Q1 写入代次 + Q2 选区锚点）**。前置：P2-02b-1b-i 与 P2-09 均已合入；在新建 worktree（Claude 派发时给出）执行。

依据：契约 `docs/refactor/cards/P2-00-interface.md` 末尾「2b-1b-i 质询裁定」Q1、Q2（唯一规格）；背景见 `cards/P2-02.result.md`「2b-1b-i 返工 1」第 4 节质询。

**Q1（解冻 Connection 的唯一一处）**
- `TerminalPTYTransport`：`write(_ data: Data, expectedGeneration: UInt64?) async`、`writeImmediately(_ data: Data, forSessionID: String, expectedGeneration: UInt64?) async throws -> Bool`；删除旧签名，迁移全部实现与调用方（`AirTTYTerminalAttachment`、`FakeTerminalPTYTransport`、`TerminalSessionCore` 写入路径、App 两处终端驱动若有直接调用）。
- `AirTTYTerminalAttachment` 原样传给 `AirTTYPTYActivity.write(…, forGeneration:)`；代次不符（含换 handle 后）→ 不写，交付一次 `.input(.discarded(bytes:))`，`writeImmediately` 返回 `false`。`nil` 仅用于尚未附着过的首写。
- Core 在准入时从 `inputGate` 取已交付可写代次填入。
- 测试：首写阻塞期间同流换代、Q44 新开、失权恢复三种交错下，旧代次输入在 Connection 层被拒且有一次 `.discarded`；正常同代写入不受影响。

**Q2（只改 `Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/TerminalStateGuard+Session.swift` 及其测试）**
- 在 `readContent` 闭包内可用的**只读**访问：每行 `isWrapped`、`logicalLineID`、`logicalCellOffset`，以及 `bufferGeneration`、`reflowGeneration`；按逻辑行拼接、保留硬换行与折行边界有效空格的只读文本读取。不公开内部可变结构，不改 P2-04 名下文件。
- Core：`.word` / `.line` 选区用历史行锚点 + 缓冲 / 重排代次提交，失效则拒绝；复制按逻辑行拼接。
- 测试：计算后提交前发生满缓冲裁行、重排、备用屏切换 → 拒绝提交；81 字符在 80 列软折行复制与硬换行对照，折行边界空格保留。

验收：SSHMonKit + SwiftTerm 全量、相关 TSan、`./scripts/check-unwired-hooks.sh`、`./scripts/test-all.sh`（direct）PASS。结果写 `cards/P2-02.result.md` 新节「2b-1b-i 质询收尾」，证据 `phase-2-evidence/p2-02b1b-q12-*`。执行约束：只用 Gemini 4 Neon (XHigh)，不要 monitor，最多 2 个子 agent（Connection、SwiftTerm+Core），不 commit、不 push，遇弹窗或锁屏只记录不等待。

## 并入本卡的 2b-1b-i 遗留（Claude 2026-12-14，依据 `dispatch/P2-02b1b-i-r2review-codex.last.md` 第 2 节；同为 Core 文件，随本卡一并修）
- **Q3 提示基线判定**：基线的加入与移除只看屏幕上原始提示匹配是否存在，与活动分类（`.aiBusy` 等优先级）无关——分类变化不得清空基线；指纹 = 种类 + 实际匹配到的规范化文本（审批菜单用实际选项文本，不用固定标签），且同屏多个匹配全部入基线。测试：回放审批 + 实时临时 busy 行出现再擦除 → 不触发；回放菜单选项 A 实时改为 B → 触发一次；同行双审批只擦左栏 → 不触发。
- **Q4 未启动即结束的反馈**：`start()` 前 `send`/`paste` 后在首帧前 `detach()` / `close()`，已记录的 `.queueFull` / `.discarded` 反馈必须经正常排空与最终发布送达，不得被未启动结束路径绕过。测试：65,536 B + 1 B 后立即 `detach()`、`close()` 两种，各断言两条反馈送达。

## 契约 §13/§14 新增职责（2026-12-14 冻结）
按 `cards/P2-00-interface.md` §14.3，本卡另负责：**§13.1 ① 的 Connection 部分**（`TerminalPTYTransport.claimControl(forSessionID:expectedGeneration:size:)`，经 `PTYFrameControl` 发 `claim_control`，写出前复核 handle / 连接身份 / 代次，不进 Q40 队列、不补发）与 **§13.2 ② 的 Core 锚定选区公开入口**。语义与测试要求以 §13.1、§13.2 为准。
