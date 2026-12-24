P0：未发现确定的错投、越权或数据丢失回归。以下为静态审查，未运行测试。  
P1：`MacTerminalHostBinding+Chrome.swift:134-143,192-199` 关闭多行确认会清掉其他分屏、同偏好库其他标签页正在等待的粘贴，用户未取消却丢失确认机会。偏好同步应与待确认事务分离。  
P1：`LocalPTYSession.swift:353-356,414-420` 本机解绑、换 Core 均未调用 `cancelTransientChrome()`，旧粘贴及 OSC52 请求可残留，后者仍可写剪贴板。  
P1：`MacLocalHostBindingTests.swift:45-77` 分屏后焦点实际在新窗格（`TerminalSplitTree.swift:43`），测试却直接向 primary 提交，无法证明当前焦点路由正确。  
P1：`MacLocalHostBindingTests.swift:48-89` 只测广播关闭，且绕过实际确认 UI。应补广播开启、确认期间切焦点、替换目标及新增分屏的投递断言。  
P2：质疑 (a) 的理由。`SSHTerminalSession+Host.swift:6-41` 计算属性没有复制状态，但确属兼容入口。删除时应将分屏初始化收为 host 的统一偏好复制操作，避免直接赋值绕过 shell 同步。  
P2：`SSHTerminalSession+InputAndPaste.swift:48-73`、`LocalPTYSession+Host.swift:38-44` 同类转发也应一起删除，后者只有测试在调用。  
P2：质疑 (b) 仅改名。`MacTerminalHostBinding.swift:17,220-233`、`SSHTerminalSessionTypes.swift:140-150` 实际由 host 存储、SSH 操作。应拆出 SSH 专属重连及转发状态，公共 overlay 与 OSC52 归 host。  
P2：`SSHTerminalSession+Host.swift:63` 防止覆盖伴随窗格的标签路由，但两个安装入口均为 nil；真正需要保护的是 `SSHTerminalSession.swift:114`，保留 `+SplitPanes.swift:113-116` 的先聚焦再开标签行为。  
P2：`SSHShellView+ContextMenu.swift:84,111-115` 本机文件菜单显示行号却丢弃定位信息（`MacTerminalHostBinding.swift:160-163`）；已有上下提示符菜单在无目标时仍可点击。localhost 有浏览器兜底，无假按钮。  
核实：`TerminalSplitContainer.swift:93-101`、`SSHShellView+Paste.swift:107-132,177-182,228` 广播关闭仅投原目标，开启时确认只投已捕获且仍在组内的目标，未见随焦点错投。  
核实：`MacTerminalHostBinding.swift:87-97` 排除自身，`SSHTerminalSession.swift:211-216` 忽略 host 发件人，无通知循环；其他持久化会话重读各自偏好，但存在上述清除待确认事务的问题。  
测试有效部分：`MacLocalHostBindingTests.swift:72-89,99-103,117-132` 确实检查了三行载荷、取消、拒绝状态、复制及偏好落盘，未证明确认条实际呈现。  
REJECT