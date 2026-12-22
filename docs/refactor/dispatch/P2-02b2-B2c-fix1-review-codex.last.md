**REJECT。** 上轮具体反例已闭合，但发现同族 P0，建议按审查纪律重新设计输出有效性。

### 1. 上轮问题

- **跨 PTY 串线已闭合**。断开时冻结输出，读取不再借用下一条 prompt；已断开块冷恢复后拒绝读取。
- **端口切屏误提示已闭合**。`TerminalHints.swift:149–176` 分别维护两套缓冲基线。
- **完成转换通过**。`SemanticShellIntegration.swift:129–145` 仅 running 块完成时交付，A→D 无 C 不再通知。

### 2. 两个疑点

**ID 分配器通过。** tracker 私有分配器只承担绑定前初始化及存档解码水位。`Terminal.swift:339,345,862–863` 覆盖安装与初始化，`SemanticShellIntegration.swift:54–60` 绑定时只抬高水位。未发现绑定前生产发号路径。

**封签转移仍有同族风险。** `Buffer.swift:430,489,637,742` 集中在复制和重排所有者，位置合理。但封签依赖会因非文本操作变化的 `contentGeneration`，导致每条保持原文的路径都必须重新证明有效性。以下两个反例表明问题尚未收敛。

### 3. 新发现

**P0：冷恢复会复活已污染的完成块。**

`CheckpointScreen.swift:15–39` 未保存封签及失效状态。`SemanticCommandBlock.swift:358–365` 恢复时只要 C/D 尚在，就对当前内容重新封签。

反例：命令完成 → 擦写 C/D 之间的无 marker 普通行 → 当前读取正确拒绝 → 保存并冷恢复 → 被改写的内容重新成为合法旧输出。

现有测试 `TerminalSemanticSnapshotTests.swift:255–286` 只验证擦写后重排，`:288–313` 只验证断开块冷恢复，缺少上述组合。

**P1：无换行输出遇到新提示符立即失效。**

`printf foo` → D → 同行 A。D 冻结封签后，A 添加 prompt marker（`SemanticShellIntegration.swift:181`），触发 `BufferLine.swift:70–71` 推进内容代次。即使输出字符完全没变，`validateSeal` 也返回失效。A 隐式完成同样受影响。

**建议**：停止逐路径补封签。重新裁定真正代表输出文本的有效性依据，保证纯 marker 更新不会使输出失效，存档恢复不能为未经证明的内容重新背书。

仅静态复审，未运行 git 或测试。