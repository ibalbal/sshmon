**审卡结论：REJECT，建议先修订设计和文件范围。两条根因成立，但现方案不能保证画面一致。**

### P0
未发现安全或数据丢失级问题。

### P1
1. **根因成立。** `arbitration.go:159-160` 已发送尺寸，`PTYControlWireTypes.swift:68-69` 已解码，`AirTTYPTYFrameSplitter.swift:162-166` 丢弃；`attach_input.go:125-137` 更新尺寸却未广播。
2. **首次附着漏尺寸。** `attach.go:121-134` 响应无尺寸，`:296-298` 仅多附着或降权时发 presence；`attach_leg.go:54-59` 允许唯一附着者为 observer。应保证每个新附着在首字节前收到尺寸。
3. **shared 设计错误。** `attach_input.go:125` 允许多人 resize，一个 PTY 却只有一个尺寸。所有端均应跟随宿主确认尺寸，shared 只赋予提交尺寸意图的权限，否则两个不同窗口必然错位。
4. **接管会提交错误尺寸。** `TerminalSessionControl.swift:41-50` 从当前网格取 claim 尺寸，改造后取到的是宿主尺寸。应取最新本地布局意图，避免接管后再二次调整。
5. **回放无法保证一致。** `arbitration.go:137-141` 合并 presence，`pump.go:103-113,131-155` 在积压输出之前发送最新尺寸。跨 resize 的历史字节会按错误尺寸解析。严格一致需要按输出偏移记录尺寸边界，或提供权威画面快照；仅补广播不够。
6. **冷恢复有覆盖窗口。** `TerminalSessionRestoration.swift:345,371-394` 恢复存档网格后释放配置闸门，此时宿主尺寸可能尚未到达。未知角色期间保留恢复网格，等待有序尺寸事件，禁止本地配置抢先覆盖。
7. **解析器另有改网格入口。** `Terminal.swift:4563-4565,4791-4793` 的 DECCOLM 直接切换 80/132 列，`TerminalSessionEventHandler.swift:113-123` 还会回发 resize。必须纳入统一策略。
8. **Go 权威值可能失真。** `attach_input.go:127-135`、`arbitration.go:236-254` 先更新状态再解锁执行 PTY 操作且吞错；`attach.go:292-297`、`pump.go:39-44` 还有延迟刷新。应统一串行提交，成功后发布。
9. **iOS 不会自动完整生效。** `MobileTerminalSessionCoreBridge.swift:166-176,204-212` 用本地布局构造展示网格和配置。核心可纠正解析，但显示、命中及尺寸标签仍可能不一致。

### P2 与所有权
10. **核心配置层作为唯一裁决点正确。** 保留本地布局意图，宿主尺寸随现有控制状态传递，实际网格复用 `currentParsedSize`，不增独立尺寸缓存。
11. **复用现有通道。** `TerminalSessionConfiguration.swift:50-75,159-190` 在提交时裁决；`TerminalSessionStreamReader.swift:54-61` 的角色事件屏障内同步重算。宿主尺寸不得进入本地 resize 合并槽或回发。
12. **恢复闸门应保留。** `TerminalSessionCore.swift:299-306` 会丢弃恢复期 resize；宿主事件不能调用该公开入口。`TerminalSessionInputGate.swift:153-156` 未检查写权限，还须处理降权前排队的 resize。
13. **shell 替换未发现独立丢尺寸。** `stream_pty_ssh_open.go:134-135,243-251` 已按缓存尺寸建新 shell 并补偿变化；`route.go:42-49` 不重置尺寸。应回归验证，避免换代清空宿主尺寸。

### 文件范围与 Metal
14. **范围不足。** 至少补 `attach.go`、`pump.go`、`TerminalSessionControl.swift`、`TerminalSessionTransportWriter.swift`、SwiftTerm 解析策略及 `WorkbenchLocalTerminalPane.swift:181-185`（真正的旁观横幅）；严格回放一致还需扩展协议与 ring 范围。
15. **Metal 等比缩小可行。** `TerminalMetalRenderer.swift:269` → `TerminalMetalSceneEncoder.swift:36,135` → `Shaders.metal:92-94` 共用坐标变换。按完整网格计算统一比例、左上锚定，并同步 `TerminalPresentedSnapshot.swift:229` 命中逆变换。
16. **过小时建议允许平移查看完整网格**，保持最低可读字号，避免静默裁掉右侧和底部内容。

仅静态只读审查，未改文件、未运行 git 或测试。