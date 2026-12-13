你是 Codex，这次**只做审查，不改任何文件**（只读）。请用中文回答。

用户要求项目做到完美：功能、架构、可维护性、用户体验都要考虑。请审 `docs/refactor/dispatch/P2-02b1a-codex.md`（即将改名交给 agy 执行），对照契约 `docs/refactor/cards/P2-00-interface.md`（§1–§3.1、§6）、`docs/refactor/cards/P2-11-interface.md`（握手，P2-11 即将合入，工作区已有实现）、`docs/refactor/TASKS.md` 中 P2-02b-1a / 1b / 2 的分工，以及当前代码（`Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`Terminal/**`）。

请回答：
1. 卡的目标、范围、文件白名单是否完整？有没有遗漏的调用方（「不打补丁」要求迁移全部调用方再删旧实现）？列出 `文件:行` 证据。
2. 与 P2-11 握手实现（`AirTTYControlNegotiator`、`renegotiate()`、`ConnectionEventStore`）是否冲突或需要衔接？
3. 与正在执行的 P2-04（只改 `Packages/SwiftTerm/**`）、之后的 2b-1b（SwiftTerm 两个接口放独立扩展文件）是否有文件或语义冲突？
4. 设计层面：有没有更简单、更好维护的方案？有没有会让执行方自行发明第二套状态机的空白？
5. 用户体验：断线、重连、恢复、背压时用户会看到什么？卡里的验收能否保证「不空白、不跳动、不重复认证」？
6. 测试与验收是否足以发现问题（真实 socket、无 sleep、无吞错）？

输出：按「阻断 / 应改 / 可选」列出，每条给证据与可直接替换进卡的文字。
