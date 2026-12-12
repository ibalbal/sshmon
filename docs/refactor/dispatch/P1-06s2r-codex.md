你是 Codex，执行 AirTTY 重构任务 **P1-06 阶段二返工：恢复新建会话的「内网穿透」选项，统一路由文案的本地化**。

**执行方说明**
- 工作区里有阶段二未提交的成果，不要回退，不要 commit，不要修改 P1-00。
- 允许修改：`App/iOS/Terminal/NewSessionSheet.swift`、`App/Shared/Route/**`、`Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYRoute.swift`、相关测试、`App/iOS/Resources/Localizable.xcstrings`（只删不加）、`docs/refactor/cards/P1-06.progress.md`、`docs/refactor/cards/P1-06.result.md`、`docs/refactor/phase-1-evidence/p1-06s2r-*`。
- 构建目录统一放在 `.build/p1-06s2r*`。

## 先读
`docs/refactor/cards/P1-06.progress.md` 的「Claude 审查 P1-06 阶段二」。

## 1 · 恢复「内网穿透（经组网）」（审查 P1）
阶段二卡漏列了这一项，属于卡的疏漏，不是执行错误。
- 在 `NewSessionSheet` 的私有 `ConnectionMethod` 中加入第五项 `meshSubnet`，界面文案为「内网穿透（经组网）」。
- 行为与派发提交 `3c2df54` 中 `transport == .meshSubnet` 的旧行为一致：显示组网节点选择和目标主机字段；必须选择出口节点，否则提示「请选择作为内网穿透出口的组网节点。」；构造的 `ServerDefinition` 带 `peerNodeID` 和 `peerRouteMode: .subnet`。
- 可选节点的筛选与 `ServerEditorView` 中 `mesh_subnet` 的规则一致。
- 补一条表单测试或验证用例：子网方式缺出口节点时被拒绝，选了节点时生成的目标带 `peerNodeID`。

## 2 · 路由文案只保留一套本地化（审查 P2）
目前有三套中英文切换：`SSHMonCore` 的 private `AirTTYRouteL10n`、`RouteBadgeView.text(_:_:)`、`AirTTYRouteBadgeSource.summary` 中的 `chinese ? :`。
- 统一用 `SSHMonCore` 的 `AirTTYRouteL10n`：改为 `public`，App 中路由相关文案（徽标、详情、VoiceOver、摘要、等待路由、已断开、重连中、已绕过代理）全部通过它取。
- 删除 `RouteBadgeView.text(_:_:)` 和 `summary` 中的手写判断。若 xcstrings 里有只服务于这几处的条目，一并删除。
- 语言判断规则保持现状：`zh` 开头为中文，其余为英文。

## 硬性要求
同阶段二卡：文件不超过 500 行，严格并发，不新增依赖，`scripts/check-unwired-hooks.sh` 通过，不得用改名、包一层或挪文件的方式绕过删除。

## 验收（写进 `P1-06.progress.md` 的「阶段二返工（Codex）」一节，并更新 `P1-06.result.md`）
1. `git grep -n 'hasPrefix("zh")\|chinese ?' -- App/Shared/Route` 为 0；`git grep -n 'func text(' -- App/Shared/Route` 为 0。
2. 新建会话五种方式的截图（iPhone，中文），放 `docs/refactor/phase-1-evidence/p1-06s2r-new-session.png`。
3. `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿。
4. 质询。
