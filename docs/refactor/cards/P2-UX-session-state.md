# 原型卡 · 终端会话状态与生命周期操作（agy 进程 S；05C / 06C 前置，**原型审批前不得接线**）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`、PLAN §5（5.1 依据、5.2「灵魂」、5.3 流程）、`.claude/skills/apple-design/SKILL.md`。** 参照已获批原型的写法：`docs/refactor/design/route-badge/`，以及 `App/Shared/InProcess/Prototypes/AirTTYRouteBadgePrototype.swift`、`App/Tests/Prototypes/AirTTYRouteBadgeSnapshotHost.swift`。所有测试和快照在前台运行，命令加 `timeout 900`。不要执行 kill / pkill，不读 `.git`，不运行 git。

## 用户目标
用户一眼看懂「这个终端现在能不能用、在等什么、我的内容有没有保存」；关闭、结束、忘记时清楚各自的后果，不会误删进程或历史。

## 要设计的状态（规格依据，原样遵守）
| 状态 | 规格 |
|---|---|
| 正在连接 / 断线正在重连 / 已断开 | 与路由徽标的「重连中 · 已等待时长」「立即重连」一致，不重复表达 |
| 启动恢复：先显示本地存档画面，后台标签切换到时才附着 | P2-00「用户体验裁定 C」 |
| 旁观（只读）+「申请控制」→「正在申请控制…」→ 获得控制 / 被拒绝 | §14.4 第 1 条，§3 控制权 |
| 历史只读：会话已结束或无法续接，可阅读、复制、搜索；要新 Shell 须明确选「重新连接」 | §13.9.2 |
| 存档状态：持续、低干扰、可查看详情；失败状态持续到下次成功；显示最近成功保存时间；容量受限时提示「最新画面暂未保存」；不重复弹窗，不占终端输出行 | `dispatch/P2-0506-plan-codex.last.md` §4.2 A，Claude 采纳 |
| 敏感会话 / 访客会话不存档：说明是策略，不能伪装成失败 | 同上 |
| 回放缺口（`restoreGap`）：提示部分历史缺失 | §3 回放与缺口 |

## 要设计的操作流程
关闭标签（保留会话）/ 结束会话（结束进程）/ 忘记会话（删除存档，可选同时结束进程），以及删除失败后的重试，依据 §13.8.2 和其增补。每个操作要说清后果：
- 结束进程必须二次确认，文案说明「进程将被结束」；
- 忘记会话说明「历史画面将被删除」；
- 键盘：⌘W 关闭标签；结束、忘记在菜单和右键里可达；iOS 用滑动或长按菜单，控件 ≥44pt。

## 平台与产出
- **平台**：macOS 终端窗口，iPhone 终端页，iPad 分屏中的一个窗格。
- **SwiftUI 原型**（假数据，不接后端）：放在 `App/Shared/InProcess/Prototypes/TerminalSessionState*` 和 `App/macOS/Prototypes/`、`App/iOS/Prototypes/` 下以 `TerminalSessionState` 开头的文件；快照宿主放 `App/Tests/Prototypes/TerminalSessionStateSnapshotHost.swift`。
  - 只能新建以 `TerminalSessionState` 开头的文件；
  - 不改任何现有文件（工程使用文件夹同步，不需要改 pbxproj，如需要改就停下说明）；
  - 不要和进程 M 的 `TerminalSessionManagement*` 文件重叠。
- **快照 PNG**：输出到 `docs/refactor/design/terminal-session-state/`，矩阵为 macOS + iPhone + iPad × 浅色 / 深色 × 默认 / 大字号。
- **流程说明**：`docs/refactor/design/terminal-session-state/terminal-session-state.md`，写清用户目标、入口、各状态的文案与 SF Symbol、键盘与手势、动效（遵守减弱动效）。
- **设计审查**：`terminal-session-state.review.md`，覆盖 apple-design 五个维度，Critical / High 必须为 0，并对照 PLAN 5.2 第 1、2、7 条：终端是主角、全局唯一的「需要你」语言、动效克制。「需要你」只用于真的需要用户操作的状态，例如被拒绝后可重新申请、存档失败，不能用于普通连接中。

完成后停止，等待 Claude 与用户审批。
