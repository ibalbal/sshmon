# 复审（续接；只读，只报 P0 / P1，≤ 6 行）
工作区 /Users/y/data/ios/sshmon-wt/p2-0506-pre。
1）你上轮的 P1（后台标签关闭未确认后无法再附着）的修复，见 TerminalSessionLifecycle.swift 的 isAwaitingDeferredAttach 分支，以及 TerminalDeferredAttachTests。
2）返工 1：ED 3 与 clearScrollback 共用 Terminal.eraseScrollback()；鼠标 encode(_:) 改为复用 encodeButton 与 encodeMouseEvent。
Claude 裁定 APPROVE。请确认已关闭，并检查有无新增 P0 / P1。
