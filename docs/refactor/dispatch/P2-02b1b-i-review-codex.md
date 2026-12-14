你是 Codex，**只读审查，不改任何文件**，中文回答。审查 **P2-02b-1b 第 i 段（TerminalSessionCore 会话核心）** 的交付，代码在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b`（未提交改动，`git -C <worktree> status` / `git diff`；新文件为 untracked）。

依据：派发卡 `docs/refactor/dispatch/P2-02b1b-codex.md`（原卡第 1、2、4 节 + 「补定修订（2026-12-14）」，补定 1–3、5–7 以你上一份 `P2-02b1b-readiness2-codex.last.md` 第一节为准）、`dispatch/P2-02b1b-i-agy.md`（本段范围）；契约 `cards/P2-00-interface.md` §1、§2、§3、§3.1；结果 worktree 内 `docs/refactor/cards/P2-02.result.md` 「2b-1b-i」节与证据 `docs/refactor/phase-2-evidence/p2-02b1b-i-*`。

只回答：
1. **阻断项**（只限正确性、并发安全、数据丢失、与冻结契约矛盾、测试造假或不能证明所声称的行为）：逐条给 文件:行、触发场景、应改成什么。重点：字节路径唯一与 `parsedOffset`、屏障顺序、`streamGap` 偏移、回放副作用隔离（含迟滞 `probeTick`）、代次分离、`close()` 未决与裁定、`detach()` 顺序、`reconnectFailed`、解析队列不在协作线程池 / 主线程调用 guard、`resetParserState` 覆盖范围、主线程状态合并发布。
2. **设计/可维护性**：只列会让第 ii 段（存档与冷恢复）或 2b-2 难以正确接入的结构问题；其余列为非阻断，进 BACKLOG。
3. 裁定 **PASS（可合入）** 或 **REJECT（附唯一一轮返工的精确修改清单）**。
