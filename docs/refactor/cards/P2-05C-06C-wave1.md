# 05C / 06C Wave 1 · 六路并行子块（Claude 2026-12-22）

前置卡 `P2-0506-pre`（`e4efe26`）与两张边界卡 `05C-0` / `06C-0`（`63b907f`、`60c2aee`）都已合入主线，门禁 PASS。以下 6 个子块**同时**执行，每块一个独立 worktree，文件互不相交。

## 每块都必须先读（按顺序）
1. `docs/refactor/cards/AGY-CODE-RULES.md`
2. 对应端的任务卡 `docs/refactor/cards/P2-05C.md` 或 `P2-06C.md`，重点读「设计质量要求」「Claude 对方案的裁定」「体验交付」三节。
3. 对应端的方案 `docs/refactor/cards/P2-05C.plan.md` 或 `P2-06C.plan.md`：本块所在小节，以及**逐文件唯一归属表**（05C 看 §3.2，06C 看 §3.3）。只能编辑表中属于本块的文件。
4. 边界契约（只读，不能修改；确实缺东西时，停下来在报告里写质询）：
   - Mac：`Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalHostContracts.swift`、`App/macOS/Terminal/Host/MacTerminalHostContracts.swift`、`docs/refactor/phase-2-evidence/p2-05c-0.md`
   - iOS：`Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalHostContracts.swift`、`App/iOS/Terminal/MobileTerminalSessionContracts.swift`、`docs/refactor/phase-2-evidence/p2-06c-0.md`
5. `docs/refactor/design/interaction-motion.md`（动效规范），以及界面相关块要用的 `.claude/skills/apple-design/SKILL.md`、`.claude/skills/emil-*`。

## 共同纪律
- 先写 RED 测试（按方案 §4 本块的清单），再实现，最后删除本块负责的旧代码。三步都完成才算完成，不允许新旧路径并存。
- 本块之外的调用方如果因为删除而编译失败：
  - 属于同端其他 Wave 1 块的，不要动，在报告里列出「留给谁」；
  - 属于 Wave 2（05C-D / 06C-D）的，只在报告里列出。
  - 本块的验收以**本块自己的测试目标和定向测试通过**为准，不要求整个 App 都能编译。不能为了让 App 编译通过去改别人的文件，也不能加兼容桥接。
- 所有命令都在前台运行并等待完成，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不要读 `.git`，不要运行 git。
- 模拟器只用分配给本块的那一台，避免和其他块冲突。
- Mac App 测试：只跑本块的定向测试类。如果测试宿主启动冲突，稍后重试，不要绕过。
- 报告写到 `docs/refactor/phase-2-evidence/p2-<块名小写>.md`，内容包括：
  - 改动 / 新增 / 删除的文件清单，以及删除了哪些符号；
  - RED / GREEN 的测试输出摘要；
  - 留给其他块的编译断点；
  - 界面块额外要写 apple-design 五维自查和动效规范自查。

  写完报告即停止。

## 子块

### 05C-A · SwiftTerm Mac 渲染宿主，删除旧 Metal / CG（worktree `sshmon-wt/p2-05c-a`）
按 05C 方案 §2.2(1)、§3.2 的「Wave 1 子块 A」、§4.2 执行。Claude 追加三条：
- 实现 `MacTerminalPresentationSink`，并按 `MacTerminalViewEventDelegate` 上报事件。
- **统一搜索值类型**：`MacTerminalSearchQuery` / `MacTerminalSearchSummary` 与 SSHMonCore 的 `TerminalSearchQuery` / `TerminalSearchSummary` 重复。把这组值类型移到 SwiftTerm 的平台无关位置（新文件 `Packages/SwiftTerm/Sources/SwiftTerm/TerminalSearchTypes.swift`），SSHMonCore 直接复用；删除 Mac 契约里的副本和 Core 里的旧定义。本块因此获准编辑 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTypes.swift`，只限这一处改动。
- 视图中不能出现任何动画驱动的终端内容变化（动效规范 §2）。

### 05C-B · 本机终端改由 netd 托管，删除 forkpty（worktree `sshmon-wt/p2-05c-b`）
按 05C 方案 §2.2(3)、§3.2 的「Wave 1 子块 B」、§4.3 执行。
- 必须保留「本机终端是真实进程，就绪信号真实」，不能出现虚假的就绪。
- BACKLOG 里的 `LocalPTYMasterIO` 截断问题，随 `LocalPTYMasterIO` 的删除一起关闭，在报告中注明。

### 05C-C · Mac 输入、输入法、选区、无障碍、命令槽、ReviewPaste（worktree `sshmon-wt/p2-05c-c`）
按 05C 方案 §3.2 的「Wave 1 子块 C」、§4.4 执行。
- 所有会话动作都只通过 `MacTerminalSessionDriver` 调用。测试用替身实现，不依赖 05C-D。
- 鼠标上报：鼠标模式开启时，滚轮发给远端；按住 Option 时在本地滚动（动效规范 §5）。
- 焦点进出使用 `TerminalInput.focus`。
- B1 回归新增的「投递有真实结果」相关用例，迁移到 `driver.deliver`。

### 06C-A · SwiftTerm iOS 渲染宿主、手势、输入法（worktree `sshmon-wt/p2-06c-a`，模拟器 iPhone 17 Pro `BD29EE5D-BB1C-4CC2-9C8E-F8F57424CFC2`）
按 06C 方案 §3.3 的「06C-A」、§4.1 执行。
- 实现 `MobileTerminalHostContracts` 中属于 06C-A 的成员。
- 滚动保留 `ScrollPhysics`；双指缩放以手势下方的字符为锚点；终端内容不做动画（动效规范 §3–§5）。
- 焦点使用 `TerminalInput.focus`。

### 06C-B · iOS 会话控制器接入 Core（worktree `sshmon-wt/p2-06c-b`，模拟器 iPhone 16 Plus `E9D4FEE9-F423-41CD-BFE5-D92D0C75B82C`）
按 06C 方案 §3.3 的「06C-B」、§4.1 执行。
- `MobileTerminalSessionController` 实现 `MobileTerminalSessionDriving`。所有状态直接投影 Core（包括 `isAwaitingDeferredAttach`、`hostedPTYSessionID`），不另存副本。
- 视图那一侧用测试替身，不依赖 06C-A。

### 06C-C · iOS 恢复入口、状态界面，删除 PersistentPTYSessionStore（worktree `sshmon-wt/p2-06c-c`，模拟器 iPad Pro M4 `712D2D73-BD69-4766-AFB3-BB85E8B2B52F`）
按 06C 方案 §3.3 的「06C-C」、§4.1 执行。
- 按 `MobileTerminalSessionDriving` 编程，用测试替身。
- 已批准的原型（`docs/refactor/design/terminal-session-state/`、`terminal-session-management/`）只是草图。要用 apple-design 和 emil 的 skill 重新推敲细节，目标是胜过 Termius、Blink 和 Prompt，并在报告中写明比原型改进了哪些地方。
- 原型遗留的两个问题要修好：「忘记」的默认按钮不能是破坏性操作；状态页不能有空白异常。
- 用 SwiftUI Preview 或模拟器截图作为界面证据，放到 `docs/refactor/phase-2-evidence/p2-06c-c/`。
