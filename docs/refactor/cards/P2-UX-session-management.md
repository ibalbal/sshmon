# 原型卡 · 会话恢复入口与会话管理（agy 进程 M；05C / 06C / 05D / 06D 前置，**原型审批前不得接线**）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`、PLAN §5（5.1、5.2、5.3、5.4 信息架构）、`.claude/skills/apple-design/SKILL.md`。** 参照已获批原型的写法：`docs/refactor/design/route-badge/` 及其原型和快照宿主源码。所有测试和快照在前台运行，命令加 `timeout 900`。不要执行 kill / pkill，不读 `.git`，不运行 git。

## 用户目标
重开 App 后，用户的工作原样回来；能找回这台机器或远端上还在运行的会话，并分清「接回原来的进程」和「新开一个 Shell」。

## 要设计的内容（规格依据，原样遵守）
1. **启动恢复**：立即恢复上次的窗口、标签和分屏布局；每个标签先显示本地存档画面；只有前台标签立即附着（P2-00「用户体验裁定 C」）。
2. **iOS 终端 Tab 的两组**（`dispatch/P2-0506-plan-codex.last.md` §4.2 B，Claude 采纳；§13.9.3）：
   - 「正在进行」：同账号且对端仍托管 → 点按接回已有 PTY。
   - 「上次画面」：直连 SSH 的历史 → 点按先进入可阅读、复制、搜索的历史画面；新 Shell 必须明确选「重新连接」。
   - 「新建终端」始终是新建，不自动挑选旧会话。
   - 收件箱、通知、工作区深链进入同一个恢复流程。
   - 不新增顶级 Tab。
3. **Mac「这台 Mac 上的会话」**（托管会话列表，05D）：位置为侧边栏「位置 → 这台 Mac」。行内显示名称、所属标签是否打开、运行时长、旁观或控制状态、路由徽标。支持的操作：接回、重命名、结束、忘记，结束和忘记需要确认（§13.8.2）。远端节点的同类列表（06D）采用同一结构。
4. **iPad 多窗格**：分屏约束遵守 §13.9.3；改变分屏操作的地方要单独出图。
5. **托管能力矩阵**（§「托管能力矩阵」）：不同会话类型可用的操作不同，界面只展示真实可用的操作（零假按钮）。

## 平台与产出
- **平台**：macOS，iPhone，iPad。
- **SwiftUI 原型**（假数据，不接后端）：放在 `App/Shared/InProcess/Prototypes/`、`App/macOS/Prototypes/`、`App/iOS/Prototypes/` 下以 `TerminalSessionManagement` 开头的新文件；快照宿主放 `App/Tests/Prototypes/TerminalSessionManagementSnapshotHost.swift`。
  - 只能新建以 `TerminalSessionManagement` 开头的文件；
  - 不改现有文件，需要改 pbxproj 就停下说明；
  - 不要和进程 S 的 `TerminalSessionState*` 文件重叠。
- **快照 PNG**：输出到 `docs/refactor/design/terminal-session-management/`，矩阵为平台 × 浅色 / 深色 × 默认 / 大字号，空列表、加载中、离线状态都要有。
- **流程说明**：`terminal-session-management.md`。
- **设计审查**：`terminal-session-management.review.md`，Critical / High 必须为 0，并对照 PLAN 5.2。

完成后停止，等待 Claude 与用户审批。
