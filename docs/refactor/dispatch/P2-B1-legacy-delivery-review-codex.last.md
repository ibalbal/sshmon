**REJECT，1 个 P1，未发现 P0。**（只读静态审查）
- **P1：macOS 拒写仍误报投递成功。** `WorkbenchReviewPaste.swift:15–17` 无条件返回 `true`；`TerminalConnectionDriver.swift:96–106` 准入失败静默丢弃，且忽略实际写入结果。只读 observer 的批注仍可能被标记为已发送（`DiffReviewStore.swift:325–341`）。
- 新测试 `M3DiffAndSourceControlAppTests.swift:230` 忽略拒写返回值，未覆盖上述误报。
- **附着配对通过。** `AirTTYTerminalAttachment.swift:333–338` 首连与重新附着统一按序发送两个事件，未发现正常路径缺失 `.controlChanged`。
- **iOS 恢复界面仍可触发。** Go 重连先发布 `.reconnecting`，经 `AirTTYTerminalAttachmentObservers.swift:322–334` 转发到控制器。
- B1 准入未放宽，macOS 分屏广播已绕开。