你是 Codex，**只读，不改任何文件**，中文回答。P2-02b-1a（f7ee8c1）与 P2-04（e58b48f…4c7533f）已合入。P2-02b-1b 已拆两段：第 i 段（会话核心）已由 agy 开工；第 ii 段（存档与冷恢复）待派。

依据：卡 `docs/refactor/dispatch/P2-02b1b-codex.md`（含末尾 Claude「规格就绪补定」1–8 与拆分）、第 i 段派发 `dispatch/P2-02b1b-i-agy.md`；契约 `cards/P2-00-interface.md`（§1、§2 全部 2b-1a 补定、§3、§3.1、§6）；已合入代码 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`Terminal/TerminalCheckpoint*.swift`、`Terminal/TerminalPTYTransport.swift`、`Packages/SwiftTerm/Sources/SwiftTerm/Concurrency/**`。

请输出：
1. **补定 1–7 的正确性**（第 i 段在跑）：只列会导致错误实现的问题（与冻结接口矛盾、语义错误、遗漏的必需事件处理），每条给出改正后的确定规则。没有就写「无」。不要提风格或可选改进。
2. **第 ii 段规格就绪**：对照已合入代码，列出卡第 3 节与补定 8 中「一个认真但不了解背景的实现者最可能做错」的点，给出可直接写进卡的确定规则；以及第 ii 段对第 i 段的接口依赖（第 i 段须预留什么、不得预留什么空壳）。
3. **第 ii 段验收清单**：只列可确定性验证的项，带建议测试名。
4. 结论：补定 1–7 是否需要在第 i 段进行中修正（是 / 否，若是逐条）；第 ii 段修订后的完整派发文（可直接作为 agy 派发卡）。
