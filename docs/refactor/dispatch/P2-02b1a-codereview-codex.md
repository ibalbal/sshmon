你是 Codex，**只读审查，不改任何文件**，中文回答。审查 agy 完成的 **P2-02b-1a** 实现。代码在独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（分支 `refactor/p2-02b1a`，基线 3d456fd，改动未提交，用 `git -C /Users/y/data/ios/sshmon-wt/p2-02b1a diff` 与 `status` 查看；新文件为 untracked）。

依据：卡 `docs/refactor/dispatch/P2-02b1a-agy.md`；契约 `docs/refactor/cards/P2-00-interface.md` §1 规则 3/5、§2（尤其「2b-1a 派发前补定」逐条）、§8.3；你此前两轮审卡记录 `dispatch/P2-02b1a-review-codex.last.md`、`P2-02b1a-rulings-codex.last.md`。

请按「阻断 / 应改 / 可选」输出，每条给 `文件:行` 证据与具体修改建议。重点：
1. **契约逐条落实**：reconnected 只在重连后发一次；ptyhost 生产代次入环与有序交接（`GenerationReader`/`GenerationWriter`、`genBounds` 记录与裁剪）、带内 `outputGeneration` 在回放与实时统一、`ackShellGeneration` 宿主输入校验（含 `WriteGeneration` 竞态）、回放段规则、合成 skip 跨链路清除、初始 `control`、`canWrite`、附着交接顺序（`ConnectionClient` 接管与放行拆分）、多生产者 `AirTTYStreamBuffer`（原子预留、continuation 不覆盖、64 KiB 切分、L1/L2 预算）、三种偏移负责人、关闭语义、`accessScope` 来源（`callerAccessScopeLocked` 是否可信、是否会一律返回空）。
2. **「不打补丁」**：旧实现是否删干净（`initialResume`、构造 `resume`、无参 `start()`、旧 `output(Data)`、attachment 裸 Data 分支、无条件 `sessionNotFound` 新开、`connectionTestEventually`）；有没有新旧并存或第二套队列/偏移/重连/握手。
3. **测试真实性**：是否真实 socket、确定性同步、无 sleep/轮询；有没有为通过而改预期值或 fake 直接返回目标值；卡验收 1–11 是否都有对应测试（列出缺的）。
4. **可维护性**：新文件职责是否清晰、单文件 ≤ 500 行、命名、并发正确性（actor 重入、锁顺序、Go 数据竞争风险）。
5. **App 机械适配**：两个平台文件的新分支是否显式处理且不引起同步 flush、重置终端、强制滚底、重复 shell 启动。
6. 用户体验相关的隐患（断线、恢复、换 shell、旁观者）。
