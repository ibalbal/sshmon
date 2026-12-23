# 复审（续接上轮；只读，只报 P0 / P1，≤ 8 行）
06C-0 返工 1 已交付，工作区同上。
注意：Core 中 hostedPTYSessionID 的实现正在改，改为在 state 提交处直接记录，删除 resolver 包装，本轮不审 TerminalSessionCore.swift。
请确认上轮 7 个 P1 在契约文件中是否已关闭：Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift、App/iOS/Terminal/MobileTerminalSessionContracts.swift，以及 Core 的 isAwaitingDeferredAttach（TerminalSessionLifecycle.swift）；并检查有无新增 P0 / P1。
Claude 裁定：契约部分 APPROVE。
