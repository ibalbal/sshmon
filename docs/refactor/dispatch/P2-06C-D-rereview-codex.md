# 复审：06C-D 返工 1（只读；只报 P0 / P1，≤ 8 行，节省额度）
工作区 /Users/y/data/ios/sshmon-wt/p2-06c-d。改动仍是未提交 diff。返工卡：/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-06C-D-fix1-agy.md。报告：docs/refactor/phase-2-evidence/p2-06c-d.md 的「返工 1」一节。
只核对你上一轮提出、Claude 采纳的 4 项，并确认没有引入新的 P0/P1：
1. AIOps 只按 peerNodeID 匹配：CockpitAIOpsDetailSheet.swift、CockpitOrchestrationStore+ScoringAndAIOps.swift
2. ⌘W 和「结束进程」确认时，把弹出时绑定的对象传给 onAction：TerminalSessionLifecycleDialogs.swift、MobileFullScreenTerminalView.swift、TerminalSessionPage.swift、TerminalRecoveryActionModifiers.swift
3. loadCheckpointRead 改为三态；读取失败时忘记操作返回 removalFailed，界面就地给出重试：TerminalStore+ColdRestore.swift、TerminalStore+Recovery.swift
4. 测试使用隔离的 Keychain 命名空间：AuthStore.swift、MobileKeychainStore.swift、测试套件
分级同上轮：P0 = 安全、数据丢失或送错对象；P1 = 用户可见的功能失败；理论窗口不报。
Claude 已经发现以下问题，会直接下发小修，你不必重复：
- signAndPasteAIOpsFix 的 writeTarget 可选，nil 分支只供测试使用
- TerminalSessionLifecycleRouter.performClose 只剩测试在调用
- MobileKeychainStore 上 readAuthBundleData / saveAuthBundleData / clearAuthBundle 只剩测试在调用
Claude 初判：4 项都已修好，APPROVE 的条件是完成上面的小修。
