**REJECT。原四项 P1 均已按返工要求修复，但发现一项新的 P1。**

1. **原四项闭合**：guard 独占代次、MainActor 同步入队、返回前复核代次、全部命中统一校验均成立。核对本机 Swift 6.4.2 标准库，`withCheckedContinuation` 使用 `nonisolated(nonsending)`，闭包在调用者 MainActor 上同步执行，入队顺序成立。

2. **新增 P1 · 滚动状态失同步**：`TerminalSessionSearch.swift:275–290`。旧查询已将 guard 滚至第 1 行，返回前被新查询取代，正确跳过状态发布。但若新查询为空、无匹配或命中已可见，`didScroll == false`，仍不发布。最终 guard 停在第 1 行，Core `state.scroll` 仍为第 21 行。新增迟到测试恰好让第二次查询再次滚动，掩盖了此反例。应由最新有效请求统一核对并同步实际滚动状态，补上述反例。

3. **补丁审查**：原全局表、双写、高度豁免及首尾抽检均已删除，未见新增测试特例或吞错。Core 死属性属已知 P2，白名单外处理合理。

未发现 P0。按仓库返工纪律，建议 Claude 重新裁定滚动状态的同步责任。