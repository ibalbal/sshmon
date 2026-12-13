你是 Codex（AirTTY 重构执行代理），在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a` 修 **P2-02b-1a 合入前最后 1 项**。只改这一处及其测试；不 commit、不 push；不进入主工作区（只读 `/Users/y/data/ios/sshmon/docs/refactor/`）。

依据：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1a-r45review-codex.last.md` 第 2 节。主动 `detach()` 返回后，最终排空任务弱引用 attachment；调用方释放 attachment、只保留 `events` 继续消费时，`deinit` 取消 `inputForwarder` 并 `buffer.abort()`，`.discarded` 与 `.ended` 可能丢失（`AirTTYTerminalAttachment+Termination.swift:226–230`、`AirTTYTerminalAttachment.swift:58–63,365–371`）。

**修法**：最终排空任务强持有完成排空所需的状态（attachment 或其排空所需的 buffer / forwarder / handle），直到唯一 `.ended` 交付；`deinit` 不得取消正在进行的最终排空。只有消费者明确放弃消费（取消对 `events` 的迭代、events 流终止）时才 abort 并释放。确认不会形成永久引用环：排空结束或消费者放弃后，全部释放（用弱引用探针断言 attachment 最终析构）。

**必测**：已接纳输入、L2 满、反馈转发阻塞 → `detach()` 返回 → 释放 attachment 只保留 `events` → 继续消费，断言收到恰好一次 `.discarded(bytes:)` 与唯一 `.ended`，之后 attachment 析构；另测同一时点消费者取消迭代 → 立即解除、全部释放。目标用例循环 100 次全部通过。

**验收**：`swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`；原卡 TSan 命令；`./scripts/test-all.sh`（direct，须 PASS）。在 `docs/refactor/cards/P2-02.result.md` 末尾追加「2b-1a 返工 6（detach 生命周期）」；证据 `docs/refactor/phase-2-evidence/p2-02b1a-r6-*`。
