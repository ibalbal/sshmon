1. `parsedOffset` 是当前 PTY 流的解析位置。`feed` 实际消费多少字节就推进多少，包含 live/replay，排除 synthetic（`TerminalSessionParserDriver.swift:240–255`）。
   同一 PTY 切换 generation 或重新附着不会重置偏移，fixture 的 `currentOffset` 也持续递增，判断成立。
   新 PTY、恢复或 `streamGap` 可重定位偏移，此时不能单凭 `>=` 判断送达，可能提前通过或超时（`TerminalSessionEventHandler.swift:188,336–383`）。
   本次 23 处均未跨越这些重置场景，且偏移等待有 30 秒超时，不会无限等待。
2. 未发现漏迁。同一 fixture 剩余的 `waitUntilParserIdle` 用于写入、交互或已确认送达后的检查，其他输出用例已有明确状态等待。

**APPROVE**