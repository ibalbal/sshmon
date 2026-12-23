**REJECT，发现 3 个 P0、2 个 P1（只读静态审查）。**
- **P0** `MobileTerminalTrustAndHosting.swift:188–219` 未校验 `loggedIn`、账号与服务端归属，缓存凭据配旧节点即可签发存档授权。`Tests+Flows.swift:120–124` 甚至将默认未登录状态判为有效。
- **P0** `MobileTerminalTrustAndHosting.swift:243–249`、`MobileTerminalSessionController.swift:235–246` 恢复时直接采用存档宿主，未与实际开流目标比对，允许 A 节点存档搭配 B 节点连接。
- **P0** `MobileTerminalSessionController+BridgeAndPreview.swift:35–38,48–52` 待确认多行粘贴未绑定原写入代次，换壳后确认会把旧命令送入新 Shell。
- **P1** `MobileTerminalSessionController.swift:275–285`、`TerminalSessionLifecycle.swift:159–167,225–229` 未登录直连无存档绑定，宿主确认退出后仍返回 `.removalFailed`，重试也无法关闭标签。
- **P1** `MobileTerminalSessionController.swift:168–172` 直接丢弃要求确认的 OSC 52 请求，`.confirmToast` 策略无法完成复制。