P0：未发现新增的确定性错投或越权回归，仅静态审查，未运行测试。  
P1：`LocalPTYSession.swift:352-354,412-431` 解绑后，`AirTTYLocalPTYSessionController+Lifecycle.swift:20-23` 仍保留旧 core 并触发状态回调，存活的 session 会重新绑定旧 core。此遗留问题使第 2 项未闭环。  
P1：`MacLocalHostBindingTests.swift:280-284` 只检查同步清理结果，未等待异步 detach 完成并验证仍处于解绑状态。  
P2：`MacLocalHostBindingTests+Routing.swift:21-31,92-113,135-142,183-202` 已覆盖焦点、广播、切焦点、新分屏及确认条按钮，但直接调用 shell，未验证 AppKit 第一响应者路由。  
核实：`MacTerminalHostBinding.swift:157-183,294-301` 换 core 清理及偏好同步已修复；`SSHTerminalSession+Lifecycle.swift:178` 停止时保留 shell，单独清理合理。  
核实：`TerminalFloatingOverlayPills.swift:14,140`、`TerminalStickyAndActionBars.swift:145` 状态读取正确，未发现旧字段残留；转发属性已删除，`SSHShellView+ContextMenu.swift:84` 本机行号已去除。  
核实：`SSHTerminalSession+SplitPanes.swift:63,71-81` 接管时重新安装回调，`MacTerminalHostBinding.swift:103-154` 为覆盖赋值，未发现重复注册或漏 attach。  
REJECT