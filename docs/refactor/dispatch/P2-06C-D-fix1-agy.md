# 06C-D 返工 1（Claude 2026-12-23，本卡唯一一轮返工）

Codex 审出 3 个 P0、3 个 P1。我逐条对照代码核实后，采纳 4 条、不采纳 2 条，理由附在后面。**只改下面 4 项**，在当前未提交的改动上继续。

## 采纳（必须修）
1. **P0 · AIOps 修复命令按标签标题匹配主机，会把命令送到错误的主机**
   - 位置：`App/iOS/Orchestration/CockpitAIOpsDetailSheet.swift:39–44`（`matchingConnectedSession`）。
   - 现状：标签标题可以被用户重命名，而且可能重复。如果另一个会话恰好叫这个名字、在列表里又排得更靠前，修复命令就会写进那台主机。这个问题在 HEAD 中就已存在，但你修改了这个文件，并且它属于「内容送错对象」，所以本轮一并修掉。
   - 改法：只用 `peerNodeID` 精确匹配，删掉按标题匹配。没有匹配到时，诚实地显示「该节点没有已连接的终端」。补一条测试：两个会话，其中一个的标题与目标 nodeID 相同，命令必须只送达 `peerNodeID` 匹配的那一个。
   - 检查 `CockpitOrchestrationStore+ScoringAndAIOps.swift` 和其他投递点，有同样写法的一并改掉。
2. **P1 · ⌘W 和「结束进程」点了确认却没有任何效果**
   - 位置：`TerminalSessionLifecycleDialogs.swift:250–262`。按钮先执行 `spec = nil`，再调用 `onAction`。而 `MobileFullScreenTerminalView.swift:386`、`TerminalSessionPage.swift:378` 的 `handleConfirmationAction` 一开始就 `guard let bound = pendingConfirmation`，这时它已经是 nil，于是直接返回。
   - 改法（结构性）：让 `onAction` 直接收到确认框弹出时绑定的 spec，例如 `onAction(action.kind, activeSpec)`。调用方用传进来的这份执行，不再回头读可变的状态，也不要依赖先清空再回调的顺序。
   - 补一条**通过视图层动作入口**的测试：模拟点击确认按钮，断言 Core 收到了 `close(expecting:)` 或 `forget(.terminating(expecting:))`。只测 router 不算数，上一轮的测试正是只测了 router，才没发现这个问题。
3. **P1 · 读存档出错被吞掉，「忘记」没删成却返回 `.forgotten`**
   - 位置：`TerminalStore+ColdRestore.swift:251–252`（`catch { return nil }`），以及 `TerminalStore+Recovery.swift:304–307`（读不到就当作已忘记）。
   - 改法：`loadCheckpointRead` 区分三种结果：「读取失败」「不存在」「找到」。读取失败时，忘记返回 `.removalFailed(hostExitConfirmed: false)`，界面就地显示「删除失败 · 重试」。只有确认不存在时才返回 `.forgotten`。其他调用 `loadCheckpointRead` 的地方，也按这三种结果分别处理，不能再出现吞错的写法。
4. **P1 · 测试改写了模拟器上共享的 Keychain 登录凭据**
   - 位置：`MobileIOSFeatureVerificationSuite+CoreIntegrationTests.swift:65`。这里调用 `updateBundle`，写进的是 App 的真实 Keychain 条目，会覆盖模拟器里原有的登录，而且测试结束后没有恢复。
   - 改法：`AuthStore` 的持久化层（Keychain 的 service / account）改为可以注入，测试使用独立的命名空间，结束时清理掉，与 `TerminalAppearanceStore.makeIsolated` 的做法一致。不允许在测试里先备份、再恢复真实条目。

## 不采纳（不用改，理由记录在这里）
- **P0「断网冷启动时，缓存的登录被当成已验证」**：不采纳。离线查看只读历史是产品功能。存档放在这台设备本地，受 Keychain 和数据保护机制保护；`restoreSession` 成功，说明 daemon 已经用这份凭据完成了启动。06C-B 的裁定针对的是 `restoreSession` 完成之前就信任 Keychain 缓存，这一点已经修好。「远端吊销设备后，离线时仍能看到本地历史」无法在本机强制执行，因为数据本来就在磁盘上，所以进 BACKLOG。
- **P0「已移除的主机仍能恢复旧画面」**：降级，改由 06D 会话管理处理。附着时用的是存档里记录的那台主机的 nodeID，mesh 身份是加密的，不会连到别的主机，所以不属于送错对象。产品上，移除主机时应该一并忘记它的存档，这属于 06D 的范围。

## 验收
- 4 项都补上测试，并先确认测试会失败（RED）。
- 在 iPhone 和 iPad 上跑功能验证套件，0 失败。
- `./scripts/test-all.sh --track direct` 与 `--track mas` 两条都 PASS。
- 在 `docs/refactor/phase-2-evidence/p2-06c-d.md` 末尾追加「返工 1」，写明每项改了什么、对应哪些测试、门禁结果路径。
