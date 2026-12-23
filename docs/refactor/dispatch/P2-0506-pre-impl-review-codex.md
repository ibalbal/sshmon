# 窄审：P2-0506-pre 实现中的存档访问与延迟附着部分（续接你上轮对卡的审查；只读，只报 P0 / P1，≤ 10 行）
工作区：/Users/y/data/ios/sshmon-wt/p2-0506-pre（`git diff` 可见）。鼠标编码与清回滚正在返工（统一为单一实现），本轮不审这两项。

请确认你上轮提的 2 个 P0、2 个 P1 是否已关闭：
- 跨节点列举：authority 按完整身份逐份签发读许可，读取后再校验一次（`TerminalCheckpointStore.reads`、`TerminalCheckpointAuthority.readGrant`）。
- 延迟附着：发布时由 publish 许可派生一次性 `.start` 许可（`deriveStartFromPublishLocked`），由 attachment 消费，延迟时不重新取权。
- 所有启动分支都走 `admitTransportStart`。
- 登出：`removeAll(for login:)` 复用 revoke 事务。

Claude 裁定 APPROVE（这部分）。另请检查有无新增的 P0 / P1。
