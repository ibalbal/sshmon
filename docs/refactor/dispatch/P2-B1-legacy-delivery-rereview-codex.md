# 复审：返工 1（续接，只报 P0 / P1，≤ 6 行）
你上轮的 P1（macOS 拒写误报已发送）已修，见工作区 `git diff`：
- `TerminalConnectionDriver.swift` 新增 `deliverData` 与 `.deliver` FIFO 项，结果是 准入 + `submit` + 仍附着在同一会话；`DeliveryContinuation` 在 deinit 时返回 false。
- `SSHShellView.deliverCurrentAttachmentBytes` 改为 async 返回结果。
- `LocalPTYMasterIO.enqueueWrite` 只有完整入队才返回 true。
- `WorkbenchReviewPaste.deliver` 改为 async，调用方均已 `await`。
- 测试断言 observer 投递返回 false、批注保持待发送，升权后返回 true。

Claude 裁定 APPROVE。请确认 P1 已关闭，并检查是否引入新的 P0 / P1。
