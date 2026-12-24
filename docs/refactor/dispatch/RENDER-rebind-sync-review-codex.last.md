1. **P0：未发现跨会话泄漏。** 切换清除来源和缓存，撤权同步解绑并隔离图层，提交前校验完整代际与访问权限（`TerminalSessionIsolation.swift:65–72,265–273`）。
2. **P1：空闲且呈现成功后、隐藏时零提交；遮挡不保证。** macOS 遮挡仅降至 30 Hz，持续丢帧会退避重提交背景帧。这是既有机制，非本次改动引入（`MacWindowRenderHost.swift:40–41`，`TerminalPresentationDemand.swift:51–59`）。
3. **P1：上一帧不一定属于当前代际。** 复制中设备换代会丢弃候选帧、消耗 `.content`，随后仅触发 `.surface`，旧帧来源被更新为新代际。若无后续输出，可能一直显示旧内容（`TerminalRenderSurface.swift:364–378,464–471`，`TerminalSessionIsolation.swift:79–83`）。
4. **未发现补丁式分支或新旧逻辑并存。** 完整帧判定已统一，候选帧替换属于结构性改动。

**REJECT**