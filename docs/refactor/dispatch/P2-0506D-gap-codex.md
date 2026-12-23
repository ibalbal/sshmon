# 05D / 06D 差距盘点（只读，节省额度；只做盘点，不要设计方案）

## 项目目标
AirTTY 是一个跨 Mac / iPhone / iPad 的终端与 Agent 工作台。

阶段 2 的最后一块是「会话可管理」：
- 用户在任何一台设备上，都能找回自己所有的托管会话，包括这台 Mac 上的和对端 Mac 上的。
- 每个会话能接回、聚焦、重命名、结束、忘记、撤销共享。
- 分清「活进程」和「上次画面」。
- 遵守零假按钮：不支持的操作要隐藏，不能只是置灰。

## 已审批的产品设计（原型是草图，行为以此为准）
`docs/refactor/design/terminal-session-management/terminal-session-management.md`：
- §2 入口表；
- §3.2 iOS 两组；
- §3.3 Mac「这台 Mac」与远端节点列表及行内操作；
- §4 托管能力矩阵；
- §5 空 / 加载中 / 离线 / 拒绝 / 删除失败；
- 文档顶部 Claude 12-22 注的产品决定。

## BACKLOG 中归 05D / 06D 的项
见 `docs/refactor/BACKLOG.md` 中「05D 范围」「06D 范围」：
- Mac 后台会话列表；
- `WorkbenchState` 的注册表与选中拆分（P1，`AppModel+WorkbenchSessions.swift:48`）；
- 移除主机时一并忘记它的存档（两端都要）。

## 要你输出（写进 -o 文件，中文，表格）
对设计稿 §2、§3.2、§3.3、§4、§5 的每一条行为，以及上面 3 个 BACKLOG 项，逐项给出：

| 行为 | 平台（Mac / iOS / 两端） | 现状：已实现 / 部分 / 缺失（文件:行） | 缺的后端能力 | 估计改动文件 |
|---|---|---|---|---|

「缺的后端能力」指 Core、netd、`PTYSessionService` 等，例如本机或对端 `ptySessions` 订阅、rename、revokeShare、共享访客列表、对端节点会话列表的路由。

另外单独列出：
1. 现有旧的会话管理入口：哪些需要在 05D / 06D 删除（文件:行）。
2. Go / 协议侧如果缺接口，列出路由和 JSON 字段。契约只能由 Claude 改，这里只列出来。
3. 你认为设计稿里有哪些地方和现有架构或能力不符，需要 Claude 裁定。

不要读 .git，不要运行 git，不要读凭据。
