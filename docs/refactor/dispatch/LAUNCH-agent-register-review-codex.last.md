P0/P1：未发现阻断问题，修复语义正确。
P2 `DaemonLaunchAgentController.swift:149-150`：注释过于绝对，`.notFound` 也可能表示服务查找错误，建议改为「可能从未注册」。
`DaemonLaunchAgentController.swift:157-168`：用户关闭开关后返回 [`.requiresApproval`](https://developer.apple.com/documentation/servicemanagement/smappservice/status-swift.enum/requiresapproval)，直接跳过注册，不会覆盖用户选择。
`DaemonLaunchAgentController.swift:161-175`：成功注册后不会重复调用。持续 `.notFound` 会反复尝试，Apple 未保证失败重试绝不触发[系统通知](https://developer.apple.com/documentation/appkit/managing-ongoing-background-processes-in-your-mac)。
`NetdNoticeCallout.swift:50-51` → `MeshDaemonController+NetdNotices.swift:92-93` → `MeshDaemonController+NetdLifecycle.swift:186`：「重试」确实重新走注册流程，并发请求会合并。
`MacDaemonLifecycleTests+LaunchAgentRegister.swift:51-155`：覆盖托管、降级、审批、错误展示及重试后接管，属于行为测试；Mock 无法证明真实系统通知行为。
APPROVE