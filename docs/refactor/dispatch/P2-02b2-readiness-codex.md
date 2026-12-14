你是 Codex，**只读，不改任何文件**，中文回答。任务：把 `docs/refactor/dispatch/P2-02b2-codex.md`（2b-2 卡，执行方改为 agy）对照**当前已合入的 Core**（`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`，2b-1b-i 已合入 1bd457e）与冻结契约 `cards/P2-00-interface.md`（含 §13/§14、§14.4 三项裁定、文末用户体验裁定）做就绪审查，并**输出一份可直接派发给 agy 的定稿卡全文**。

要求：
1. 先列出原卡与现状的冲突 / 过时项（文件:行），以及 §14.2 合并后的新增职责是否都有可验收条目。
2. 依赖：2b-1b-ii（存档 / 冷恢复、⑧⑨）与 Q1/Q2 收尾卡（Q1 写入代次、Q2 选区、① transport claimControl、Q3/Q4）尚未合入。指出 2b-2 哪些部分依赖它们，能否拆成「可与 ii 并行（文件不重叠）」与「须等合入」两段；如能，给出两段各自的允许修改文件清单，并确认与 ii（`dispatch/P2-02b1b-ii-agy.md` 允许修改清单）及 Q1/Q2 卡零重叠。
3. 定稿卡：目标、允许 / 禁止修改文件、实现要求（逐条对应 §13.1 Core、§13.3、§13.4、§13.6、§13.7 与原卡 1–3 项）、必须删除的旧符号、RED-first 测试清单、验收命令（含 `./scripts/test-all.sh` direct PASS、TSan）、证据路径、并行子 agent 文件归属（≤3）。用中文，可直接派发。
