## 06A+B 合并复审：REJECT（仅一项阻断）

Claude 的结构性裁定基本成立。**06B 四项全部闭合，06A 仍有一条绕过焦点所有者的输入路径。** 建议由 Claude 直接收尾，无需重新派发整轮返工。

### 一、遗漏的阻断项

**P0｜关闭非活动窗格搜索栏可能导致输入错投。**

`TerminalSessionPage.swift:36–59,136–145` 的搜索栏关闭动作直接调用 `session.terminalView.becomeFirstResponder()`，而焦点回调只挂在终端视图的点击手势上。

反例：

1. 双屏 A、B，在 A 打开搜索栏。
2. 切换到 B，A 的搜索栏仍然存在。
3. 关闭 A 的搜索栏，A 直接取得第一响应者，树焦点和活动标题仍指向 B。
4. 后续键盘输入可能发往 A。

这是静态可构造的错投路径，尚未模拟器复现。应由协调器统一处理搜索关闭后的焦点恢复，确保树焦点与输入目标一致。同步收拢 `TerminalTabStrip.swift:227–230` 的键盘切换入口。补关闭非活动窗格搜索栏后实际输入目标的回归测试。

### 二、重点裁定

| 审查项 | 结论 |
|---|---|
| `claimOrDeferFocus` / `hadPendingFocus` | **接受**。`MobileFullScreenTerminalView.swift:12–50` 将尚未完成的焦点请求转交最新活动会话，挂载时校验目标身份。未发现新的确定性异步抢夺。`becomeFirstResponder()` 返回失败未处理属 P2。 |
| `wireSession` 的 `precondition` | **接受**。`TerminalStore.swift:461–462` 检查不可变依赖的程序员不变量，已迁移的生产、Demo、Preview 注册路径均同源。建议将 `wireSession` 收为 `private`。 |
| 封顶偏移 | **正确**。控制器 `:162–175` 与外观扩展 `:183–201` 以半点量化为基础，0.25 阈值能区分实际变化，封顶保留偏移且反馈独立。 |
| A7-Ops | **通过**。测试 `:452–479` 经真实 ReviewStore、Bridge、Attachment 写入指定 FakePTY，验证内容、括号粘贴及兄弟零写入。属于真实业务操作，尚未覆盖 UI 点击到回调绑定的完整链路。`start(using:)` 注入合理。 |
| A8 | **通过**。`:420–430` 验证临时缩放隔离、Store 版本不变、全局更新保留偏移及重置。 |
| 其余返工 | **通过**。右侧菜单、统一 `displayedLayout`、真实宿主挂载、外观唯一注入、环境同步、截图错误传播均已闭合。 |

### 三、微修建议

1. **本轮修**：协调器改为必需参数，测试显式构造。UIKit 宿主内部的弱引用允许可选。
2. **本轮修**：隔离域创建收敛到一个 throwing 实现，Preview 便利入口显式处理失败。
3. **P2 BACKLOG**：隔离域残留。多数 B 测试已有 `defer` 清理，仅剩部分 Demo、Preview、A 测试可能累积。优先由创建方管理清理，不重新引入控制器保活句柄。
4. **P2**：`+TerminalSplitTests.swift:87–94` 的 `waitUntilConnected` 缺少超时和其他终止状态处理，夹具异常可能挂住套件。

**验收边界**：报告记录 RED `40/6`，双模拟器 GREEN `46/0`，hooks 与 Apple standards PASS。本次只读复审，未运行 Git 或测试。原生 `replaceLeaf` 继续按既定安排单独处理。