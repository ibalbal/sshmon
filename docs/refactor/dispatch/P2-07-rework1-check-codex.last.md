1. **原两个 P1 均已解决。** Caps Lock 不再触发跟随，Shift+PageUp 本地按下后不会发送 release，且所有 release 均不触发跟随。
2. **P0：无。**
3. **P1：本地按下后，自动重复可能泄漏到远端。** 按住 Shift+PageUp，先松 Shift，继续按住 PageUp，重复事件会发往远端并回底，但最终 release 被 `.local` 丢弃。见 `SSHShellView+KeyboardAndPaste.swift:219、250、281、316、390`。
4. **P1：已发送的按键可能丢失 release。** 按住方向键后另一按键开启 IME 预编辑，此时松开方向键，`hasMarkedText()` 会直接丢弃已登记的 release，远端可能卡键。见同文件 `316–317`，属于既有判断。
5. **P2：** 失焦时清空路由，同一会话恢复焦点后才松键也会丢失 release。见 `SSHShellView.swift:345`。
6. 路径核查：功能键、Ctrl/Meta、fallback、普通 `insertText` 和 `doCommand` 均传递来源事件；修饰键独立收发；Delegate 的 `from:nil` 未找到生产调用方。
7. 新测试覆盖原两个 P1，未覆盖上述交错事件。仅静态审查，未运行测试、未修改文件。

**REJECT**