你是 Codex，**只读审查，不改任何文件**，中文回答。审查 agy 完成的 **P2-04 共享终端渲染内核**。代码在主工作区未提交改动（`git status` / `git diff`，基线 c3dfe10；`Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/` 等为 untracked）。

依据：派发卡 `docs/refactor/dispatch/P2-04-agy.md`；契约 `docs/refactor/cards/P2-00-interface.md` §1、§5.1–§5.3（尤其 §5.2.1 全部，含体验语义与 Surface 策略表）、§9、§10、§11；结果 `docs/refactor/cards/P2-04.result.md`；证据 `docs/refactor/phase-2-evidence/p2-04-*`；你此前的讨论 `dispatch/P2-04-discuss-codex.last.md`、`P2-04-design-codex.last.md`、`P2-04-ux-codex.last.md`。

按「阻断 / 应改 / 可选」输出，每条给 `文件:行` 证据与具体修改建议。

## 一、头号问题：交互延迟「平台下限」是否成立
结果称本机 60 Hz 下 `CAMetalDisplayLink` 有约 4T（≈ 66 ms）平台唤醒下限，所以 UX #2/#3/#8（回显 P95 ≤ 1T 等）无法达到，标「待 P2-08」。证据 `phase-2-evidence/p2-04-displaylink-floor-probe.txt`（`swift -e` 脚本，floating NSWindow + layer-hosting NSView + CAMetalLayer 子层，每次 unpause 前 2–3 个 drawable 被丢弃，即使稳态 tick 3 也是回调后约 64 ms 才上屏）。
请判断：
1. 探针方法是否可信（窗口是否 key / 是否被遮挡、CAMetalLayer 作为子层而非 view 的 backing layer、`displaySyncEnabled`、`maximumDrawableCount`、`presentsWithTransaction`、是否走 direct-to-display、colorspace / EDR 合成、脚本进程是否前台 App）。稳态 4T 是否说明测量或配置有误。
2. 内核设计是否把这个延迟固化：空闲时暂停 display link → 每次按键都遭遇「unpause 后前几帧被丢」。业界终端（Ghostty、iTerm2 Metal、Alacritty、kitty）在 macOS 60 Hz 下回显通常 1–2 帧。给出既符合契约（只用 Metal、渲染线程不阻塞主线程、不轮询）又能把离散交互压到 ≤ 2T 的方案选项及取舍，例如：输入锚点到达时在渲染线程直接 `nextDrawable` + present（不经 display link）；交互后保持 link 运行一段窗口；不 pause 而只降帧；`CAMetalLayer` 作为 backing layer；`presentsWithTransaction=false`；`maximumDrawableCount=2/3`。说明哪个最好、是否需要改契约。
3. 结果中的 Release 性能数字（`p2-04-release-bench.txt`）是否在测真实东西：测量起点、终点（必须是 presentedTime）、是否样本足够。

## 二、常规审查
1. 契约 §5.2.1 逐条落实：`bind(to:)`、`TerminalRenderInvalidation` 原因与常驻 CFRunLoopSource、`copyFrame` Bool 语义、调色板快照、清屏提示与 DEC 2026、搜索当前命中、`TerminalPresentedSnapshot` 唯一映射、`TerminalLayoutSnapshot`、会话隔离、光标与连字、闪烁规则、Surface 策略、可访问性、signpost 与 HUD、图片 M2（Kitty 含虚拟 placement、Sixel、iTerm）、恢复可验证（仅 `Update.drawable`、`addPresentedHandler`）。
2. 新增的「`TerminalRenderSurfaceMailbox` 被丢弃呈现最多重试 3 次」「帧级缓存 `TerminalFrameLineBuilder`」「`preferredFrameLatency` 1.0」是否正确、是否掩盖问题。
3. 「不打补丁」：契约「共享与命名」允许抽出的共享底层是否真的删了旧重复实现；有无新旧并存、第二套调度 / atlas / 着色器。不得接 App、不得改 `ST/Mac/**`、`ST/iOS/**`、`AppleTerminalView.swift`：核对。
4. 测试真实性：无 sleep / 轮询；GPU 测试是否真跑（跳过的列出）；有没有为通过而放宽断言、用 fake 直接返回目标值；14 项功能验收与 12 项体验验收逐项核对（覆盖 / 部分 / 不通过）。
5. 并发：渲染线程不碰活 `Terminal` 与视图树、锁预算、Swift 6 严格并发、生命周期（解绑、窗口迁移、设备失效）。
6. 可维护性：文件职责、≤ 500 行、命名、为下游 P2-05/06/07 留的接口是否好用。
