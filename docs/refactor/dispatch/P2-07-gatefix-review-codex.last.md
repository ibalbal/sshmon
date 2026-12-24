静态审查 `20004883..bafbe2d3`，未修改文件、未运行测试。无 P0。
- **P1 · 本地化遗漏** `App/iOS/Terminal/TerminalTabStrip.swift:302–309`：「更多」菜单仍使用「回到最新输出」「锁定历史滚屏」，iOS 目录缺这两个键，英文界面会显示中文。前者应复用「回到最新」。这是既有遗漏。
- **P2 · 芯片不变量未完整守住** `TerminalTabChip.swift:136,288–294`：真实芯片的 tooltip 读取 `tabActivitySubtitle`，经 `SSHTerminalSession+NotificationsAndViewport.swift:14–15`、`SSHTerminalSession+StateForwarding.swift:110,121` 订阅整个 `core.state`。滚动仍会触发该依赖，见 `TerminalScrollPublication.swift:53`。
- **P2 · 测试覆盖不足** `ObservationAndActivitySnapshotTests.swift:118–160`：移除新输出合理，五个属性的负向断言仍有效，OSC 133 / htop 正向对照有效。但漏测上述 tooltip，且第 134 行直接赋值 RTT 快照，未验证实际传播链。
- **P2 · 重复状态** `JumpToLatestButton.swift:11–32`：`capped` 可由 `count` 推导，建议改为计算属性，避免构造矛盾状态。已记入 `BACKLOG.md:271–273`。
- **本地化主体通过** `JumpToLatestButton.swift:28–33,139–157`、两端 `Localizable.xcstrings:4–117`：中文、英文的 1 行、N 行、999+ 均正确，按钮和无障碍值共用文案，六个新增键齐全。
- **语言刷新通过** `AppLanguageStore.swift:105–117`、`ApplicationDelegate.swift:49–66`、`ApplicationDelegate+MainMenuBuilder.swift:108,131`：SwiftUI 跟随环境，AppKit 使用 `menuTr` 并重建菜单。`JumpToLatestPrototypeTests.swift:38–57` 仅验证目录，未验证运行中切换。
- **高度裁定同意** `MobileIOSFeatureVerificationSuite+TerminalAppearanceTests.swift:256–258,293–296`：24pt 封顶独立断言，1400 是布局失控保护，调整合理。
- 未发现新增的语言特判、旧本地化路径并存或吞错。阻断项是英文菜单遗漏及真实芯片依赖未被测试覆盖。
REJECT