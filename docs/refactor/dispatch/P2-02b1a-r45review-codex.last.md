## 裁定：REJECT

**返工 4 已闭合。返工 5 的原始缺陷已修复，但仍有一个反馈丢失的阻断时序。**

### 1. 结算与测试屏障

| 审查项 | 结论 |
|---|---|
| N2 写成功结算 | PASS。`AirTTYPTYActivity.swift:474–480` 在发布 `.sent` 前完成记账，外层不再重复结算。 |
| N2 测试屏障 | PASS。`FlushTests.swift:35–52,70–109` 确实暂停在写任务返回后、补发循环恢复前，且取消不会提前解除屏障。 |
| detach 原始缺陷 | PASS。主动分离会结算 pending 和 staged 输入，再结束反馈流。 |
| 两种 EOF 顺序 | PASS。`ConnectionPTYSessionsTests.swift:448–490` 真实固定了写入先于恢复、恢复先于写入两种顺序。 |
| 满 L2 屏障 | PASS。`OpeningDrainTests.swift:31–58` 在消费者继续读取前等待两次 detach 返回，覆盖接管前后两种情况。 |

### 2. 正确性与死锁

- **内部换链未发现误丢输入。** `AirTTYTerminalAttachment.swift:251` 仍调用保留 pending 的 `detach()`，主动分离才调用 `detachForTermination()`。
- **未发现满 L2 导致 detach 等待反馈而死锁。** 最后的反馈排空已移入独立任务。

**阻断项：主动 detach 返回后，释放 attachment 可能截断尚未交付的反馈。**

涉及 `AirTTYTerminalAttachment+Termination.swift:226–230` 和 `AirTTYTerminalAttachment.swift:58–63,365–371`。

可发生以下交错：

1. 已接纳输入，反馈转发因 L2 满而阻塞。
2. `detach()` 返回，后台任务仍在等待补发任务或 `run()` 结束。
3. 调用方释放 attachment，仅保留 `events` 继续消费。
4. 后台排空任务弱引用 `self`，attachment 可以提前析构。`deinit` 会取消 `inputForwarder` 并执行 `buffer.abort()`，导致 `.discarded` 和 `.ended` 无法保证交付。

消费者没有明确放弃消费，违反补定第 3、8 条。现有满 L2 测试没有固定这个生命周期交错。

建议让最终排空任务保证 attachment 存活至反馈转发完成，并补充 detach 返回后释放 attachment、仅持有事件流继续排空的回归测试。

### 3. 最终结论

**REJECT，仅上述生命周期竞态阻断合入。** 无其他范围外阻断意见。

本次为只读静态复审，未修改文件、未重新运行测试。上述阻断项来自代码时序分析，尚未动态复现。两张派发卡在指定 worktree 中缺失，审查采用了主工作区对应的同名卡。