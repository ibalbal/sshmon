**REJECT｜只读审查发现 3 个 P0、3 个 P1。**

- **P0** `AuthStore.swift:156–158`：Go 恢复允许跳过刷新、忽略服务端同步失败（`mesh_auth.go:242–263`、`mesh_engine.go:193`），断网冷启动仍可将缓存登录判为已验证并授权读取存档。
- **P0** `TerminalStore+ColdRestore.swift:30,155–168,403–407`：先恢复后查询对端，且目标解析失败时直接用存档节点 ID 构造可信目标。已移除的主机仍可恢复旧画面。
- **P0** `CockpitAIOpsDetailSheet.swift:39–44`：允许按可重命名的标签标题匹配节点 ID，其他会话同名且排列靠前时，命令会投递到错误主机。
- **P1** `TerminalSessionLifecycleDialogs.swift:256–262`：先清空 `spec` 再回调，导致 `MobileFullScreenTerminalView.swift:386`、`TerminalSessionPage.swift:378` 直接返回，⌘W 和页面结束进程确认无效。
- **P1** `TerminalStore+ColdRestore.swift:251–252`、`TerminalStore+Recovery.swift:304–307`：吞掉存档读取异常，删除未执行却返回 `.forgotten`。
- **P1** `MobileIOSFeatureVerificationSuite+CoreIntegrationTests.swift:65`：测试调用 `updateBundle` 写入共享 Keychain，覆盖模拟器已有登录凭据，测试结束未恢复。