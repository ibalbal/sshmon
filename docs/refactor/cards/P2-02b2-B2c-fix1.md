# P2-02b-2 B2c · 返工 1（agy，单进程；本卡唯一返工轮）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据 `docs/refactor/dispatch/P2-02b2-B2c-review-codex.last.md`（Claude 已核对 `TerminalStateGuard+Semantics.swift:174–195`、`Terminal.swift:381–387,2203`）。worktree `/Users/y/data/ios/sshmon-wt/p2-02b2c`，在现有未提交改动上修改；白名单同 `P2-02b2-B2c.md`。不读 `.git`、不运行 git、不跑 test-all.sh。

## 目标
命令输出只属于那条命令：换 PTY、裁行、擦写、重排、冷恢复之后，读旧命令要么得到它真实的输出，要么明确失败——绝不把别的内容（新 shell 横幅、后来写入的行）当成旧输出交给 Bot / Diff。

## 1.（P0）输出边界归块自身，读取不再反推
- 现状：`TerminalStateGuard+Semantics.swift:176` 优先用下一条 prompt 推旧块终点，绕过断开时记录的边界；反例：running 输出 `lineA` → 换 PTY → 新 shell 输出横幅 → 新 OSC 133 A → 读旧块含横幅。断开只记行 ID，同行追加也会污染。
- 裁定：块在**结束或断开时**把输出终点（行身份 + 列）写进块自身的生命周期状态；读取只用块自身的起止，不从下一条 prompt、当前行或光标反推旧块终点（只有 active 且未断开的块才以光标为实时终点）。
- 有效性用**一个依据**：沿用 B2a 命中有效性的基础——逻辑行身份 + 内容代次。块记录其起止行的身份与内容代次；读取时任一行被裁掉、擦写（含 C/D 之间无 marker 的普通行，`Terminal.swift:5368–5377`）、同行追加或重排导致身份 / 代次不符 → `.notFound`（已裁）或 `.stale` / `.unavailable`（按契约语义，报告说明映射）。
- 删除与 marker 分开维护的 `invalidatedOutputBlockIDs`、`detachedEndLogicalLineIDByID` 及 `noteErasedMarkers` 一类逐路径失效记账，归并进块状态；`activeRangeHint` 若仍需要，说明其为何不是第二份状态。
- 断开边界不在存档中：冷恢复后无法证明终点的已断开块读取返回失败，不猜。
- 测试：跨 PTY 后新 A、同行追加、C/D 之间普通行擦写、重排、裁行、冷恢复。

## 2. 块 ID 唯一所有者
- `Terminal` 持有唯一的引用型分配器；两个 Buffer 的 tracker 共用；tracker 的 `nextBlockID` 改为读写该分配器的计算属性（存档 `CheckpointScreen.swift:63,104` 不改，读写的仍是同一份）。Buffer 安装时（含存档解码出的 Buffer）一次性绑定并吸收存档水位，只抬高不回退。
- 删除 `syncSemanticBlockIDHighWaterMark`、`Terminal.swift:2203` 逐标记同步与 `metadataByID.keys.max()` 全表扫描。

## 3.（P1）端口基线按缓冲身份
- 反例：回放普通屏 `localhost:5173` → 实时进入空备用屏并完成一次探测 → 返回普通屏，历史端口被当成新提示（`TerminalHints.swift:83–97,146–157`）。
- 裁定：基线按缓冲身份（普通 / 备用）分别保留，切屏不清空另一缓冲的基线；换 PTY / 换代时整体撤销。不新增扫描器。补切屏回归。

## 4. 完成语义（Claude 裁定）
- 只有到达 executed（OSC 133 C）的块结束时才交付 `commandFinished`；A→D 无 C（空回车、提示符处 Ctrl-C）只更新快照、不交付完成事件。补测。

## 交付
RED → GREEN；SSHMonKit 与 SwiftTerm 定向 + 同过滤器 TSan；B1 / B2a / B2b 定向不回归；删除符号 grep 零命中。报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2c.md`「fix1」节（含 §4 自查）后停止。
