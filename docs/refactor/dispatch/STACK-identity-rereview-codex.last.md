### 1. 上轮问题复核

| 问题 | 结论 | 文件:行 |
|---|---|---|
| 跨主机冷恢复 | 已解决 | `MacTerminalColdRestoreCoordinator.swift:215–219,261–275`、`AppModel+TerminalColdRestore.swift:116–126` |
| Bot 额度接力 | 已解决 | `AppModel+WorkbenchBots.swift:110–114`、`WorkbenchBotStore+Resume.swift:85–92` |
| 时间线键 | 已解决 | `WorkbenchCompanionDrawerView.swift:58–65,115–118` |
| 跨主机通知定位 | 已解决 | `AppModel+TerminalFeatures.swift:181–191,233–238` |
| `tab?.id ?? id` | 已解决 | `LocalPTYSession.swift:383–385` |
| `?? paneID` | 已解决 | `WorkbenchState.swift:149–158`、`WorkbenchBrokerCoordinator.swift:223–226` |

### 2. 类型边界

7 处均为真实边界，未发现借构造器绕过类型检查。
持久化解码 `TerminalIdentity.swift:16–18,38–40`；broker `WorkbenchBrokerCoordinator.swift:223–226`；通知 `RuntimeOptions.swift:188–189`；无障碍 `WorkbenchStageResolution.swift:135`；写入目标 `WorkbenchM3Wiring.swift:373`；存档 `AppModel+SessionManagement.swift:209`；iOS 适配 `TerminalStore+Directory.swift:104`。

### 3. 新设计与回归

- **P1 新回归：远端首面板分离再挂回后，绑定粘贴可能失败。** 重开复用原 paneID（`AppModel+SessionManagement.swift:209,236`），旧标签的 `session(for:)` 仍返回已离树的 primary（`TerminalSplitContainer.swift:147–149,314–319`）。投递遍历先命中旧 Core 并直接返回拒绝（`WorkbenchM3Wiring.swift:379–383`、`TerminalSessionDelivery.swift:55–56`）。
- **P1 残留：Bot 自身审批点击无响应。** 收件箱调用聚焦，但 `.bot` 直接返回（`WorkbenchInboxSection.swift:62–63`、`AppModel+WorkbenchSessions.swift:295–298`）。旧路径也存在该缺口。
- 泛型分屏树及 `requesters(boundTo:)` 未发现其他新增 P0/P1。

**REJECT**（静态复审，未运行测试）。