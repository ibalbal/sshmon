**REJECT（只读复审）。上轮其他四项已关闭，仍有以下问题。**
- **P0-1 未完全关闭** `MobileTerminalTrustAndHosting.swift:242–253`、`AuthStore.swift:71–81` 冷启动缓存可同时提供匹配的凭据和 `loggedIn` 状态，仍能签发授权。须由 06C-D 保证只传入实时验证结果。
- **P1 新发现** `TerminalSessionLifecycle.swift:179–186,244–253` 已登录新建会话若首次附着前连接失败，`access != nil && !attached`，即使没有存档，明确忘记也会永久返回 `.removalFailed`。
- `noCheckpoint` 未发现误删路径。已有绑定先走授权删除，`.noCheckpoint` 仅返回成功，不操作磁盘（`:166–172,193–200`）。