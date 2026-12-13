你是 Codex，**只读审查，不改文件**，中文回答，简洁（≤ 150 行）。

你上一轮审了 2b-1a 卡（`docs/refactor/dispatch/P2-02b1a-review-codex.last.md`）。Claude 据此在契约 `docs/refactor/cards/P2-00-interface.md` §2 新增「2b-1a 派发前补定」一节，并重写了卡 `docs/refactor/dispatch/P2-02b1a-agy.md`。请核对：
1. 每个阻断项（B1–B7）与应改项（M1–M9）是否都被正确裁定或写进卡；有无遗漏或曲解。
2. 重点审 Claude 对 B4 的方案：`shellReplaced` 增加 `atOffset`（仍立即发送），`session`/`replayBoundary` 增加 `replayGenerations: [{offset, generation}]`，ptyhost 在回放环旁记录随环裁剪的代次边界，Swift 按偏移定界；当前可写代次与输出段代次分开。对照 `mesh/ptyhost/{route,pump,attach}.go` 判断：是否可实现、是否有边界情况（环裁剪掉边界、atOffset 早于客户端当前偏移、多次连续换 shell、ptyhost 重启）、是否有更简单的方案。
3. 回放段规则（新边界取代旧回放不发 replayEnded；ended 结束活动回放不发 replayEnded）与初始控制状态（`control` 字段、可写条件 `role == controller || writeMode == shared`）是否会让 1b / 2b-2 出问题。
4. 卡的 swarm 文件归属是否有交叉或遗漏。

输出：「通过」或逐条「需改：原文 → 建议文字」。
