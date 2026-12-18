你是 Codex，**只读审查，不改任何文件**，中文回答。审查 **P2-02b-1b-ii 存档与冷恢复**（worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b-ii`，未提交改动，基线含 2b-1b-i 合入 1bd457e）。依据：派发卡 `docs/refactor/dispatch/P2-02b1b-ii-agy.md`（你起草）、契约 `cards/P2-00-interface.md` §2/§3/§6、§13.8、§13.9 与文末用户体验裁定 A/B/C/D/E（主工作区为准）；worktree 内 `docs/refactor/cards/P2-02.result.md`（2b-1b-ii 部分）、`phase-2-evidence/p2-02b1b-ii-*`（含 71 项矩阵、真实 netd R1–R3 日志）。
首轮审查须看补丁代码、可维护性、架构，不只看完成度：
1. 存档格式与写入：原子性、版本、身份绑定、节流去重、失败状态（裁定 A 持续低调状态）是否正确；强退 / SIGKILL 下不丢一致性。
2. 冷恢复：先显示合法本地画面、不等网络、不重复创建 shell；offset / 代次 / `replayFrom` 缺口判断；`.observe` + 无 lease；历史只读（裁定 B）；`TerminalForgetOutcome` 与关闭语义（裁定 D）；可信归属与托管资格（⑨）。
3. 与 2b-1b-i 的单字节路径、屏障、回放副作用隔离、输入门是否被绕开或出现第二条路径；是否有新旧并存、兼容分支、`try?` 吞错、轮询、睡眠。
4. 测试是否测到行为（RED-first 是否真实）；R1–R3 真实 netd 证据是否可信；TSan 覆盖。
5. 裁定 **PASS** 或 **REJECT**：阻断只列正确性 / 数据一致性 / 安全 / 契约违背，逐条文件:行与场景；其余列「非阻断」。若 REJECT，给出可直接派发的精确修复清单。
