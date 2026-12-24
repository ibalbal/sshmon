**REJECT（P1，静态审查，未重跑测试）**
1. §5.3 大部分已有实现和测试，缺少以下覆盖。
- 修饰键只验证了 Shift，遗漏 Caps Lock。单纯点击、实际复制操作后保持历史位置也缺直接断言。
- 缺少 Kitty 模式下本地翻页完整按下、松开事件的回归测试。
2. 存在两个可见失败，均在默认开启输入跟随时发生。
- **P1** Kitty `reportAllKeys` 下单按 Caps Lock 会回底。`SSHShellView+KeyEventMapping.swift:52` 将其映射为修饰键，`TerminalSessionInputs.swift:37–42` 却未排除它。
- **P1** Kitty `reportEvents` 下 Shift+PageUp 按下翻历史，松开又触发输入跟随回底。见 `SSHShellView+KeyboardAndPaste.swift:243–253、310–319`。
- 两项均为既有路径在本卡验收中的遗漏。本次新增接线未发现回底停在中间、计数停更或备用屏提示异常。
3. 未发现三端独立计算状态、新旧生产路径并存、新增吞错或假按钮。Core 统一节流及重新取样设计成立。