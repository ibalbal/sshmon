# 复审（续接上轮；只读，只报 P0 / P1，≤ 6 行）
06C-B 返工 1 已交付：fail-closed 的可信身份、恢复上下文与开流目标一致、多行粘贴在弹出时绑定 writeTarget、无存档绑定时确认退出即关闭（Core Lifecycle）、OSC 52 确认事件。另外按 Claude 裁定扩展了 MobileTerminalPresentationEvent。
请确认上轮 3 个 P0、2 个 P1 都已关闭，并检查有无新增 P0 / P1；尤其是 TerminalSessionLifecycle.swift 中 beginForget 的 noCheckpoint 判定是否会误删有存档授权的会话。Claude 初判 APPROVE。
