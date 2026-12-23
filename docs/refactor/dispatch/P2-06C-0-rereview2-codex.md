# 复审（续接；只读，只报 P0 / P1，≤ 5 行）
1）hasLiveOrConnectingTransport 已排除 isAwaitingDeferredAttach（MobileTerminalSessionContracts.swift:365–367）。
2）hostedPTYSessionID 改为：handleAttached 返回唯一一次解析得到的 hosting，由 ParserDriver 在 parserQueue 上记录并随快照发布；resolver 包装和锁已删除。请审 TerminalSessionCore / ParserDriver / CheckpointController 的 diff，以及 TerminalSessionDeferredAndIdentityTests（含合并窗内 attached+ended）。
Claude 裁定 APPROVE。
