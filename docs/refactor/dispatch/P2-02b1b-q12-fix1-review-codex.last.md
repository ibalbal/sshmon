**结论：REJECT。原 4 项复现场景均闭合，fix1 新增 1 项 P1。**

### 1. 原问题复核

| 问题 | 闭合 | 依据 |
|---|---|---|
| P0 同代次换 PTY 后旧输入串会话 | 是 | `AirTTYTerminalAttachment+Input.swift:52` 显式令牌校验 handle 身份、代次及准入快照。 |
| P1 启动前输入静默丢失 | 是 | `TerminalSessionStreamReader.swift:44` 首次 attached 才放行队列，未绑定输入明确退回。 |
| P1 菜单中间选项变化漏报 | 是 | `TerminalScreenActivityProbe+Patterns.swift:298` 中间选项纳入指纹。 |
| P1 busy 遮挡新增审批漏报 | 是 | `TerminalHints.swift:135` 通过展示条件后才登记已发布集合。 |

**写入资格核对通过。** 可缺省 TaskLocal 已删除，普通写与即时写均要求显式令牌。macOS `TerminalConnectionDriver.swift:95`、iOS `MobileTerminalSessionController.swift:372` 均在入队前经过 Core 准入，无原直写路径。

### 2. 新增阻断问题

**P1 · 多栏菜单误报审批。** `TerminalScreenActivityProbe+Patterns.swift:298`、`TerminalHints.swift:84`。

复现场景：回放左栏审批菜单，首末选项之间有一行左栏为空、右栏显示动态状态 `10:00`。实时仅将右栏更新为 `10:01`。

分栏时空字段被移除，右栏状态被当作第 0 栏菜单中间选项，导致审批指纹变化，未改变的回放审批再次触发。此前仅收集首末选项时不存在该误报。

未发现新增 P0。只读静态复审，未运行 Git 或测试。