**REJECT**

只读对照指定主线，发现 1 项 P0、3 项 P1。以下路径默认相对 `App/iOS/`。

**阻断项**

- **P0｜可能误结束替代进程** — `Stores/TerminalStore+Management.swift:24–28,63–74`，`mesh/ptyhost/ctrl.go:93–111`。未打开行在第 1 代弹出确认，宿主随后换成同 ID 第 2 代。确认只比对本地缓存，Go 按 ID 查找并结束当前进程。现有测试只覆盖已打开标签收到换代事件，未覆盖此反例。
- **P1｜未登录时丢失直连入口** — `Stores/TerminalStore+Directory.swift:75–76`、`Stores/TerminalStore+Recovery.swift:10–12`。仅配置本地 SSH 主机、没有 Mesh 登录时，已打开的直连标签从列表和搜索消失。主线 `TerminalStore+Recovery.swift:16–26` 明确保留这些标签。
- **P1｜Q2 删除可能假成功** — `Stores/TerminalStore+Directory.swift:163–174`、`Stores/TerminalStore+Management.swift:91–115`。首次读取存档失败，但远端列表成功。结束未打开的 PTY 后，因没有 checkpoint 引用直接返回 `.forgotten`，没有行内重试。恢复读取权限后旧存档仍可能出现。
- **P1｜接回后遗留旧存档** — `Stores/TerminalStore+Recovery.swift:31–42`、`Stores/TerminalStore+Management.swift:87–89,133–144`。存档 A 暂时不可读时接回会生成新 UUID B。随后忘记或结束只清理 B，A 未纳入清理。`Testing/MobileIOSFeatureVerificationSuite+DirectoryTests.swift:307–329` 只验证接回成功。

**测试与其他发现**

- **P2｜删除了仍值得保留的断言** — 主线 `Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift:255–277` 验证离线行禁止结束确认、忘记确认不触发 terminate，以及跨组去重。新 `+DirectoryTests.swift:86–116,330–332` 未完整覆盖这些行为。
- **P2｜删除重试覆盖减弱** — 主线 `Testing/MobileIOSFeatureVerificationSuite+Fix2Tests.swift:159–182` 覆盖未打开托管行仅忘记、连续删除失败及恢复。新版 `:84–106` 将该托管场景换成结束，未验证失败重试期间原进程持续存活。
- **P2｜计数疑点成立** — `Cockpit/CockpitTerminalsView.swift:52–54,147–153,290–294`。「全部」只计活跃行，截图实际为活跃 1、历史 1。主线 `:283` 已有此问题。

**其余核验通过**

- 旧能力矩阵已删除，`TerminalRecoveryPolicyModels.swift:6–79` 只剩确认模型。`TerminalStore+Directory.swift:94–127` 使用 Core 投影，未发现完整的第二套矩阵。
- 访客结束权限成立。`mesh/ptyhost/caller.go:67–85`、`env_test.go:223–236` 确认同授权可结束、跨授权拒绝。
- 深链按节点新开的回退已删除，见 `Cockpit/MobileAppModel+Cockpit.swift:375–390`。
- 离线接回复用原 Core，结构性解决了原 UUID 冲突，见 `TerminalStore+Recovery.swift:16–23,59–65`。
- 改名确实调用 `ptySessions.rename`，见 `TerminalStore+Management.swift:31–52`。普通删除失败也已按行保存和重试，见 `:153–172`。

指定主线下测试文件实际为 **−451 / +451 行**，未复现 −2134 行的统计。以上为静态审查，未运行测试、git 或读取凭据。