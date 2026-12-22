**APPROVE。** 空段提前跳过不会破坏回放或实时输出边界。
空回放由独立的 `replayEnded` 屏障结束，生产端直接忽略空数据帧（`AirTTYPTYFrameSplitter.swift:106,133,216`）。
首个非空 live 段仍正常建立基线并启用探测，插件订阅与统一节流路径正确。
本轮静态复审未发现新增 P0/P1。