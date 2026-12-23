**REJECT — 上轮 7 个 P1 的契约缺口均已补齐，另发现 1 个 P1。**
- P1 `MobileTerminalSessionContracts.swift:365–370`：`hasLiveOrConnectingTransport` 未排除 `isAwaitingDeferredAttach`。损坏存档回退时 `link == .connecting`，实际 transport 尚未启动（`TerminalSessionDeferredAndIdentityTests.swift:91–97`），会误计入运行列表、Live Activity 和 Mesh 保活需求。应直接消费 Core 的延迟附着状态。
- 未发现 P0。按要求未审 `TerminalSessionCore.swift`。