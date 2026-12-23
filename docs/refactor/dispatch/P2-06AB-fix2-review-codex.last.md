## 06A+B fix2 复审：APPROVE

**上轮唯一 P0 已闭合，未发现新增 P0/P1。**

- **搜索关闭**：`TerminalSessionPage.swift:57,370–376` 已统一调用 `activate`。协调器在工作区未展示、`focusSession` 失败时直接返回；目标未挂载时延迟交接，挂载后重新核对活动会话身份，未发现旧请求抢焦点路径。
- **键盘显隐与退出**：`MobileFullScreenTerminalView.swift:27–36,59–62` 均清除待处理焦点请求，仅操作当前活动会话。终端与 Store 目录的四处直接响应者调用均位于协调器内。
- **行为回归**：`TerminalSplitTests.swift:268–294` 覆盖非活动窗格搜索关闭、键盘收起与恢复，并验证树焦点、第一响应者及实际输入目标一致，另一会话零输入。

**验收证据**：报告 RED `46/1`，双模拟器 GREEN `47/0`，两项静态门禁 PASS。此次仅静态复审，未运行 Git 或测试。

同意 Claude 裁定，可以合入。