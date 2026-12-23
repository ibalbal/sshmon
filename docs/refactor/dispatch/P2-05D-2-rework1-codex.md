只读审查给出 REJECT，全文见本工作区 docs/refactor/dispatch/P2-05D-2-review-codex.last.md。Claude 核实后裁定如下。这是**唯一一轮返工**，请从结构上修复，不要打补丁。

**必须修（P1）**
1. 分屏时分离主窗格 A 之后，A 无法接回或查看上次画面。窗格的身份和标签的身份必须分开，接回 A 只能定位到 A 自己。
2. 接回 A 时连带激活整个标签，B 也被附着了。接回只能操作目标窗格（计划 §5）。由执行层按 openTab 的窗格定位只激活这一个窗格，不要遍历整个标签的 activate。
3. 宿主确认存活、标签是非 deferred 的 .historyOnly 时，Directory 提供了 attach，执行层却会抛出 changed，这是一个假按钮。能力判定和执行要一致，修在唯一的所有者处：要么 Directory 在这种情况下不提供 attach，要么执行层能真正完成接回。选择用户体验更好的那一种，并说明理由。
4. 列表过期时，已附着的新会话被误判为已结束。改由 Directory 统一裁定存活：本机已附着的标签（openTab attached）优先于列表缺席，列表缺席永远不能把已附着的会话判为 ended。加表驱动测试。
5. 第二套判定：MacSessionCommands.swift:70–79、ApplicationDelegate+MainMenuBuilder.swift:68–72、SSHTerminalSession+Connection.swift:72–85。所有管理入口（包括菜单栏的「重新连接」）只能读取 Directory 的 actions，删除 App 层自己的禁止或放行逻辑。已结束时「重新连接」的文案和行为必须一致：要么显示「新建 Shell」，要么不提供，两者只能选一。
6. 「等待路由」没有修完：WorkbenchTopBar.swift:123–125 在运行本机 PTY 时仍然构造 .session(nil)。本机终端不显示路由，删除这条路径，并加一条测试：完整窗口里不出现「等待路由」。

**顺手修（P2，同一个所有者处，改动很小）**
7. TerminalSessionDirectory 为未验证宿主生成的 retryRemoval 行，callerRole 不要硬编码为 .owner：按删除失败记录里保存的角色生成；没有记录角色时，不进入管理列表（C14）。

**不修**：访客 PTY ID 复用（P0 降为 P2，ID 是随机生成的，碰撞属于威胁模型之外）；移除主机时登录变化导致静默跳过（记入 BACKLOG）。

交付：先 RED 后 GREEN，定向测试全部通过。在 result.md 新增一节「返工 1」：逐条写明根因（文件:行）、修法、删除的符号和测试。规则与第一次相同。
