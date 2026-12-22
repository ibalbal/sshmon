**REJECT。** 你的 ID 裁定成立，另有一项 P0 输出串线和一项 P1 端口基线问题。建议一次结构性返工。

### 1. 块 ID 所有权 — 必改

`Terminal.swift:381–387,2203,2239` 与 `SemanticShellIntegration.swift:39,196–198` 确实维护两份计数器。更严重的是每次 OSC 133 都执行 `metadataByID.keys.max()`，历史增长后每条命令都要遍历全部元数据，违反 §8.3。

赞成 **Terminal 独占引用型分配器**。tracker 的 `nextBlockID` 作为存档兼容计算属性，恢复只抬高水位。注意存档解码会独立构造 Buffer，应在安装时一次性绑定分配器并吸收存档水位。删除所有逐标记同步和全表求最大值。备用屏本来不处理 OSC 133，无需额外分配逻辑。

### 2. P0 — 旧命令可读到新 PTY 的输出

`SemanticShellIntegration.swift:85–100` 记录断开时的逻辑行，但 `TerminalStateGuard+Semantics.swift:174–195` 优先采用**下一条 prompt** 推导旧块终点，绕过了记录的边界。

确定性反例：

1. 旧命令 running，输出 `lineA\r\n`。
2. 更换 PTY，新 shell 输出 `new-shell-banner\r\n`。
3. 新 shell 发 OSC 133 A。此时读取旧块，新横幅被归入旧命令。

现有 `TerminalSemanticSnapshotTests.swift:167–185` 恰好在第 3 步之前结束。另外，断开时只记录行 ID，同行追加也会污染旧输出。

**同族问题确实存在。** `invalidatedOutputBlockIDs`、`detachedEndLogicalLineIDByID` 和 `activeRangeHint` 并非全部重复状态，但前两者与 marker 分别维护有效性，且断开边界没有进入存档。`noteErasedMarkers` 只处理带 marker 的行，擦除并重写 C/D 之间的普通输出行也不会使旧输出失效（`Terminal.swift:5368–5377`）。

建议将输出有效性和终点归入块自身的统一生命周期。断开后无法证明完整边界时拒绝读取，不再从下一条 prompt 或当前行反推。补测跨 PTY 新 A、同行追加、中间行擦写、重排及冷恢复。

### 3. P1 — 历史端口仍可重新出现

§0 固定持有 `LocalhostPortHint` 的方案可接受，空插件与节流处理合理。普通同屏回放基线成立，但 `TerminalHints.swift:83–97,146–157` 只按当前可见端口集合维护基线。

反例：回放普通屏 `localhost:5173` → 实时进入空备用屏并完成一次探测 → 返回普通屏。基线已被清空，历史端口被当作新提示。应按缓冲身份保留历史基线，补切屏回归，不增加扫描器。

### 4. 其余裁定

- **完成转换通过**。A 隐式结束与 D 共用 `finishBlockIfUnfinished`，连续重复 D 被抑制（`SemanticShellIntegration.swift:149–179,257–273`）。但当前 `A→D` 无执行记录也产生完成，需明确是否允许该语义。
- **坐标与模式通过**。`TerminalStateGuard+Semantics.swift:280–320,326–347` 统一取活动缓冲，备用屏返回空块，无展示坐标混拼。
- §6 既有 TSan 竞态和 iOS 正则同意记 BACKLOG。

本次仅静态审查改动片段，未运行 git 或测试。