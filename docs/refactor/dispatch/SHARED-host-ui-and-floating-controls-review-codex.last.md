VERDICT: REJECT
P0: 3 | P1: 4 | P2: 3

核心阻断项是共享访客身份没有贯穿整个会话生命周期。正常新建 watch tab 的路径基本正确，但已有 pane 复用、冷恢复和终止后的清理仍有越过隔离边界的路径。

## P0 — 数据与控制权隔离

### 1. 已有 owner pane 被复用为访客会话

**位置** `AppModel+SessionManagement.swift:204–230`、`SSHTerminalSession.swift:154–170`、`LocalPTYSession.swift:91–122`

目录现在保留 `source.tab`，但已有 tab 的附着分支没有验证 pane 的 `isSharedGuestSession`。

当同 key 的普通 owner pane 处于 `.disconnected` 或 `.failed`，宿主列表返回 `.share` 时，目录允许 `.attach`，随后直接复用原 pane。即使本次 resume 禁用了 confirmed control，原 pane 仍持有 owner checkpoint 上下文，且关闭、持久化策略仍按普通会话执行。

**影响** 访客输出可能写入 owner 存档，接管后的关闭也可能进入终止流程。

**修复** 将会话归属纳入 pane 的复用条件。归属不一致时禁止复用，通过统一工厂创建独立的临时 watch pane。

### 2. 冷恢复先消费 owner checkpoint，再判断访客身份

**位置** `MacTerminalColdRestoreCoordinator.swift:252–297,329–345`、`AppModel+TerminalColdRestore.swift:224–245,253–256`

`resolveLeafIntentAndMode` 已使用 checkpoint 计算目标 PTY、resume offset 和控制租约，之后才判断 `isSharedGuestSession`。将 `checkpointRead` 清空无法撤销已经生成的 `resolved.intent`。

此外，远端 primary 和 companion 的恢复工厂均未传递 `leaf.isSharedGuestSession`，peer 路径也没有获取对应宿主的访客身份。

`MacSessionDirectoryTests.swift:378–382` 已证明携带归档租约的 resume 可以生成 `.auto`。

**影响** 命中旧 manifest 或同 key 存档时，存在继承 owner 恢复参数、静默申请控制及重新启用存档的路径。

**修复** 在解析 checkpoint 之前确定会话归属。临时 watch 应从冷恢复计划中剔除。若确需恢复访客叶节点，应从无归档、无租约、`.observe` 的独立计划构造，并贯穿全部工厂。

### 3. 访客终止清理重新拾取 owner pending removal

**位置** `AppModel+SessionManagement.swift:155–158,303–333`

目录虽然隔离了 `removalFailure`，但 `.terminate` 成功后仍无条件调用 `removeSessionHistory`。该方法重新按 `row.id` 查询 `pendingRemoval`，并优先选择 `pending?.core` 和 `pending?.tab`。

同 key 存在 owner 待删除记录时，清理目标可能变成 owner Core，随后执行 `forget(.historyOnly)` 并清除 pending 记录。

**影响** 访客终止可能误删 owner 历史或关闭错误的显示对象。

**修复** 将访客终止后的处理限定为释放已确认的 watch attachment、移除对应显示并刷新目录。访客不应进入 owner 历史删除事务。

## P1 — 用户可见功能与交互

### 4. 宿主记录消失后，访客目录退化为普通 owner 会话

**位置** `TerminalSessionDirectory.swift:52–59,89–103,132–149`、`AppModel+SessionManagement.swift:282–286`

访客身份完全依赖当前 `source.info`。访客退出后若宿主列表删除该记录，仍打开的 watch tab 将进入 `ownActions`，重新获得 `.forgetHistory`、`.reconnectNew`，同 key checkpoint 也可能重新出现。

同时，浮层仍可能显示「中断」，但找不到具有 `.terminate` 的目录行时回调直接返回，没有反馈。

**修复** 让临时 watch 身份随打开的 pane 进入目录投影，直至显示关闭。中断按钮的可用性应来自同一份管理能力状态。

### 5. 左右浮层没有避让机制，窄分屏会发生遮挡

**位置** `TerminalStageLeafHost.swift:133–193`、`WorkbenchLocalTerminalOverlays.swift:29–107`、`TerminalStickyAndActionBars.swift:16–64`、`TerminalFloatingCapsuleChrome.swift:131–138`

左右两组独立 `.overlay` 都使用完整画布宽度。sticky 的命令区域允许占用 260pt，另有复制和跳转按钮，右侧动作又使用水平 `fixedSize`。

在已有测试采用的 220pt 窄 pane 中，sticky 与访客控制、广播或 OSC 52 同时出现时，布局没有任何互斥、换行或降级机制。

**影响** 左侧操作可能被右侧胶囊覆盖，安全提示或按钮也可能被裁切。

**修复** 采用统一的顶部浮层布局，优先保障安全操作，根据可用宽度压缩、折叠或错行排列左侧辅助信息，保持整个布局位于 canvas overlay 内。

Apple HIG `layout.md › Adaptability` 明确要求 “Design a layout that adapts gracefully and consistently.”

### 6. Manifest 仍保存临时 watch tab 的选中 ID

**位置** `AppModel+TerminalColdRestore.swift:286–305,316–330`

`workbenchTabs` 和 workspace 的 `tabs` 已过滤访客，但 `selectedTabID` 仍取自未过滤的运行时注册表。

选中 watch tab 后保存布局，窗口记录可能引用根本不存在于持久化 tabs 中的 ID。Workspace 同时存在普通 tab 时，还会影响恢复时前台叶节点的选择。

**修复** 先生成最终持久化记录，再从其有效 ID 集合解析窗口选择和前台状态。

### 7. 「本机已接管」没有以 `.controller` 为正向依据

**位置** `TerminalSessionStatusBanner.swift:51–60`、`SSHTerminalSession+StateForwarding.swift:113–125`、`WorkbenchLocalTerminalPane.swift:70–78`、`LocalPTYSession.swift:217–224`

当前判断实际上是已附着且未匹配只读 observer 分支。远端 `controlState == nil` 时同样满足该条件。

**影响** 附着完成但控制状态尚未到达时，可能提前显示「本机已接管」，误导用户认为已经获得输入权限。

**修复** 将访客控制状态统一投影为等待确认、旁观、申请中、已接管。只有明确收到 `.controller` 才显示已接管。

## P2 — 工程纪律与验证不足

### 8. 多行粘贴按钮未统一保证 28pt 命中区

**位置** `TerminalMultilinePasteSlot.swift:41–64`、`TerminalStickyAndActionBars.swift:19–39`

粘贴和永久关闭提示按钮依赖 `.controlSize(.regular)`，取消按钮的尺寸约束放在 Button 外层，sticky 命令按钮仅明确限制高度。现有代码无法证明全部实际命中区达到任务要求。

**修复** 统一使用具有明确最小交互区域的按钮样式，并验证实际命中边界。`accessibility.md › Mobility` 给出的 macOS 默认目标为 28×28pt，本任务明确采用该标准。

### 9. 新旧布局序列化实现并存

**位置** `WorkbenchLocalTab.swift:43–75`、`AppModel+TerminalColdRestore.swift:333–357`

保留了未经筛选的 `layoutRecord`，同时新增 `persistentLayoutRecord`，远端又独立实现一次过滤和树裁剪。

**修复** 收敛为唯一的可持久化布局生成器，统一叶节点资格、树裁剪、host 选择及窗口引用校验，删除旧实现。

### 10. 测试覆盖了正常流程，遗漏关键反例

**位置** `MacSharedGuestAndFloatingControlsTests.swift:36–149,153–249,253–395`、`TerminalSessionDirectoryTests.swift:103–171`、`MacTerminalFlickerStructuralTests.swift:406–429`、`MacLocalHostBindingTests+Routing.swift:298–318`

现有测试确实验证了部分真实行为，包括调用计数、PTY 存活、存档为空、画布高度和终端行数。但仍缺少以下验收证据。

- 同 key owner pane、checkpoint、pending removal 与访客共存时的附着及终止。
- 携带 owner 控制租约的访客冷恢复，以及宿主列表删除记录后的退出态。
- 本地 `.observe` 请求参数、远端实际 claim 次数、接管后的 `.closeDisplay` 和混合分屏关闭。
- Manifest 的窗口选择引用。当前 `persistedManifest?.workbenchTabs.isEmpty ?? true` 在 manifest 保存失败时也能通过。
- 实际点击接管与中断胶囊、窄分屏左右浮层不重叠、远端点击透传、实际 resize 调用次数。
- OSC 52 和广播安全提示同时出现的布局。新增测试的注释提到了 OSC 52，但测试体没有设置对应请求。

应通过真实挂载、事件注入和外部可观察结果验证上述行为。

## 已通过的核验项

| 检查项 | 结果 |
|---|---|
| 指定基线下 `mesh/` 差异 | PASS，0 个文件 |
| `git diff --check` | PASS |
| 27 个修改文件及两个新增文件行数 | PASS，Views 最大 342 行，其余最大 496 行 |
| 宿主记录存在时的 `visitorActions` 矩阵 | PASS |
| 新建 watch pane 的 checkpoint 禁用及终止回调接线 | PASS |
| `topChrome` 与旧 stage 顶部布局移除 | PASS |
| Liquid Glass、材质回退、降低透明度、增强描边及降低动态效果 | 静态检查通过 |
| 零假按钮检查 | PASS，153 个 hook，141 个已接线，12 个允许项 |

**验证边界**：全程只读，未修改任何文件。沙箱禁止 Bash 创建 heredoc 临时文件，因此通过管道执行了 `check-unwired-hooks.sh` 的原始 Python 检查主体并取得 PASS。未运行会写入构建产物的 XCTest、双轨门禁或截图验收，也未超出指定改动范围检查后端实现。

**最终结论**：必须先收敛访客会话归属与生命周期策略，消除上述三个隔离漏洞，并补齐窄分屏及异常状态的行为测试，才能通过审查。