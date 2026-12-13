你是 Codex，只读，中文回答。你刚完成 P2-02b-1a 返工 1 复审（`docs/refactor/dispatch/P2-02b1a-r1review-codex.last.md`，REJECT）。Claude 据此起草了下面的「阻断修复补定」，准备只针对阻断派一轮窄修复（代码在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`）。

请逐条判断：能否闭合你列出的对应阻断；有没有新的竞态、死锁、协议歧义或体验问题；有没有更简单、更统一的设计；是否遗漏你复审第三节中的阻断。最后给出修订后的完整条文（可直接写进契约），保持简洁。


**2b-1a 阻断修复补定**（返工 1 复审后，2026-12-13；依据 `dispatch/P2-02b1a-r1review-codex.last.md`）：
- **换代放行顺序**：Swift 收到换代（`shellReplaced` 或 `replayBoundary` 可写代次变化）后，activity 立即进入「换代未确认」状态，拒绝或暂存新输入；`.shellReplaced(generation:)` **交付到 L2 消费者**、Q40 处置完成之后才发送 `ackShellGeneration` 并解除该状态。ACK 写失败时 `.shellReplaced` 仍已交付，附着按写失败语义结束或恢复。
- **交接屏障无条件**：每个新 handle 创建即处于「未放行」状态，与是否有旧输入、旧输入是否被丢弃、是否 Q44 新开无关；`attached` 与初始 `controlChanged` 交付到 L2 之后统一放行。opening 阶段的普通写入同样受该屏障约束。
- **写权限两次校验**：输入在发起时校验 `canWrite` 与代次，不满足立即拒绝（attachment 产生 `.denied`；P1 直接调用方得到抛出的错误）；实际写 wire 前再校验一次，期间状态变化导致不满足的按 `inputDropped` 处置。发起时无权的输入在之后获得权限也不发送。
- **续接携带附着意图**：`openPTY` 的续接参数增加 `attachIntent`（`"observe"` | `"auto"`），attachment 以最后交付给消费者的角色决定：observer → `observe`，否则 `auto`。对端 bridge 新建时按 `attachIntent` 选择附着方式，本机托管续接同样遵守；任何续接都不得让 observer 自动成为 controller。golden 增加此字段（数量变化写入结果）。
- **关闭请求可关联、结果不丢**：关闭控制帧携带客户端生成的 `requestID`；宿主对每个附着只保留「最近一次未决关闭」一个槽位（新请求覆盖旧请求，旧请求视为被取代），裁定结果是该槽位的状态而不是有损队列中的一项：`closeDenied{requestID, reason}` 在交付前不被 presence 或其他拒绝挤掉，leg 换链后由 bridge 重新交付；写入类拒绝与关闭拒绝分开，写入类可合并计数。客户端 `close()` 结果分四种：宿主结束进程（唯一 `.ended`）、宿主拒绝（恰好一次 `.controlDenied`，附着保持，可再次关闭）、发送失败或结果未知（`.ended(error:)` 带明确错误，**不得**报告为正常结束）、调用方主动放弃消费。只有与 `requestID` 匹配的拒绝才清除未决关闭。
- **控制帧真实计费**：编码后超过 `maxSingleEventBytes` 的控制帧视为协议错误终止附着，不截断账面成本；宿主产生的原因文本在宿主侧按 UTF-8 边界限制为 ≤ 1 KiB。测试改为验证该协议错误。
- **终态前排空**：上游错误或升级终止时，先停止新读取，已被 L1 接纳的事件按序交付给 L2 消费者，然后交付唯一终态；只有消费者主动放弃消费时才丢弃。
- **恢复触发不依赖边沿**：链路状态订阅携带单调递增的链路代次；attachment 以「链路代次变化且当前为 up」判断恢复，不依赖观察到 `.down → .up` 边沿，订阅缓冲可以只保留最新值。
