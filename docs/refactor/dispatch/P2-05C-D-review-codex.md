# 审查：05C-D Mac 集成（只读；只报 P0 / P1，≤ 10 行，节省额度：先 grep 再读需要的文件）
工作区：/Users/y/data/ios/sshmon-wt/p2-05c-d。改动是未提交的 diff（git diff HEAD，新文件已 add -N），共 133 个文件，删除比新增多。
- 卡：docs/refactor/cards/P2-05C-D.md、P2-05C.md、P2-05C.plan.md
- 报告：docs/refactor/phase-2-evidence/p2-05c-d.md（§6 是行为对照表）
- 旧代码副本：.parity-head/App/macOS/（HEAD 版本，用来比对功能有没有丢）

项目目标：Mac 上的本机终端和远端终端全部改用共享内核 TerminalSessionCore，由它作为唯一所有者；删掉旧的 Mac 会话状态机；静默冷恢复（只在已验证的账号下、主机身份一致时）；登出时撤权；确认类动作（⌘W / 忘记 / Diff 批注 / Bot / 广播）在弹出确认时就绑定目标；零假按钮；不打补丁（不为单个场景加分支、不新旧并存、不吞错）。

分级：
- P0：安全问题、数据丢失、内容送错对象
- P1：用户可见的功能失败，或相对 .parity-head 丢失了功能
- 理论竞态不报

重点查：
1. 冷恢复：在账号未验证或 hostNodeID 不一致时，是否会展示存档内容；登出后是否还有可读的画面。
2. AppModel+TerminalTabLifecycle：⌘W 和「忘记」的确认，是否在弹出时就取得 currentAttachmentIdentity，并在执行时使用 close(expecting:) 或 .terminating(expecting:)。
3. Diff / SourceControl / Bot / 广播投递：是否在触发时捕获 TerminalWriteTarget；焦点切换后是否会串到别的会话。
4. 对照 .parity-head，旧菜单、右键菜单、标签栏、命令面板里是否有用户能用的功能被删掉而没有替代。
5. SSHTerminalSession+Lifecycle.swift 里的 pendingSemanticBaselineTask：基线是否真能在新 shell 的输出被解析前取到；有没有更结构化的做法（例如让语义块自带 shellGeneration）。
6. 是否有吞错、只为测试开的分支、新旧路径并存。

Claude 初判：APPROVE 待定。已看过的部分：日志型的 catch 都落在后台保存路径上，可以接受；--snapshot 是早就存在的命令行钩子。
