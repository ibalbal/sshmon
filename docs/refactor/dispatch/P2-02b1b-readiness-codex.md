你是 Codex，**只读，不改任何文件**，中文回答。P2-02b-1a 已合入（f7ee8c1），Connection 接口冻结。下一张卡是 **P2-02b-1b**（`docs/refactor/dispatch/P2-02b1b-codex.md`），由你执行。派发前做一次「规格就绪审查」——目标是**派发后不再边做边补规格**。

依据：卡本身；契约 `docs/refactor/cards/P2-00-interface.md`（§2 全部 2b-1a 补定与冻结名称、§3/§4/§6 等 Core 与存档相关节）；已合入的 Connection 代码（`Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`mesh/ptyhost/**`）；`docs/refactor/cards/P2-02.result.md`「2b-1a」各节与交接清单；`docs/refactor/BACKLOG.md` 中归属 2b-2、P2-05/06 的条目；TASKS.md 中 P2-02 行。

请输出：
1. **卡与冻结接口的不一致**：卡里引用的类型、事件、语义是否与已合入代码一致（如 `AirTTYTerminalEvent` 新事件 `.shellReplaced`、`.controlChanged`、`closeDenied` 的呈现、`attachIntent` / `controlLease`、`detach` 处置语义、偏移负责人、`TerminalPTYTransport.start(_:)`）。逐条给出卡需要改的句子。
2. **会被实现错的地方**：按「一个认真但不了解背景的实现者最可能怎么做错」列出规格缺口，每条给出应补的确定规则（可直接写进卡）。
3. **范围与拆分**：这张卡能否在一次交付内达到可合入；若太大，给出按「每段可单独合入、可验收」的切法（最多 2 段）。
4. **验收清单**：可确定性验证的验收项（测试名建议、门禁命令），去掉无法客观验收的表述。
5. 结论：「可直接派发」或「按上面修改后派发」，并给出修订后的完整卡文（可直接替换原卡）。
