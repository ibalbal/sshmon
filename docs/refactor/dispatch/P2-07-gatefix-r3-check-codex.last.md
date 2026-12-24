1. P1 已修复。`TerminalTabStrip.swift:307` 的三元字面量会推断为 `LocalizedStringKey`，`StringProtocol` 重载标有 `@_disfavoredOverload`。
2. iOS 两个键均有英文译文，分别为 `Jump to Latest` 和 `Lock Scrollback`。指定 diff 未发现新增问题。
APPROVE