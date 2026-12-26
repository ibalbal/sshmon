## R2 3 项 P2 逐条核验

| 编号 | 结论 | 核验依据 |
|---|---|---|
| P2 #1 | **已解决** | `SSHTerminalSessionTypes.swift:115-128`、`SSHTerminalSession.swift:204-208`、`SSHTerminalSession+Lifecycle.swift:188-190`。状态所有者统一触发变更回调，直接写入路径已闭合。`MacTerminalFlickerStructuralTests+StageAndContainer.swift:261-266` 覆盖直接写入后的焦点收回。 |
| P2 #2 | **已解决** | `MacTerminalFlickerStructuralTests+StageAndContainer.swift:354-372`、`SSHShellView+EventDelegate.swift:85-95`。明确验证离屏且无 geometry hold，覆盖重绑零提交及重新挂载至 1x 窗口单提交。 |
| P2 #3 | **已解决** | `MacTerminalSurfaceView.swift:63-71`、`SSHShellView+EventDelegate.swift:104-114`。托管渲染子视图拒绝 responder，独立使用保持原行为。`MacTerminalFlickerStructuralTests+StageAndContainer.swift:221-225,242-252` 覆盖整个窗格的焦点归属及直接获取 responder 的绕过路径。 |

## 新发现

- **P0**：无
- **P1**：无
- **P2**：无

只读静态复审已核对 HEAD `968ec94d`、基线以来全部 18 个增量文件及 R2→R3 的 5 个文件。`git diff --check` 通过，未重新执行 GUI 门禁。

VERDICT: APPROVE (P0: 0 | P1: 0 | P2: 0)