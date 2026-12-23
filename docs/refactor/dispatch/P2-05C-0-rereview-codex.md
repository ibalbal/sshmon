# 复审（续接上轮；只读，只报 P0 / P1，≤ 6 行）
05C-0 返工 1 已交付：
- Driver 收为 Core 子集：测试目标中有 extension TerminalSessionCore: MacTerminalSessionDriver {}，空实现即可编译；
- 呈现相关的方法移入 SwiftTerm 的 MacTerminalPresentationSink，视图注入接口见 Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalHostContracts.swift；
- 新增 TerminalInput.focus，编码复用 Terminal.encodeFocus。
Claude 已知：MacTerminalSearchQuery / Summary 与 Core 的类型重复，由 05C-A 负责统一（类型移入 SwiftTerm，Core 直接复用），本轮不报。
Claude 裁定 APPROVE。请确认上轮 3 个 P1 已关闭，并检查有无新增 P0 / P1。
