# AirTTY（原 SSHMon）vNext 重启总方案：本机优先、跨机原生的终端与 AI 多智能体工作台

> **文档状态**：权威总规划 **v4.1（AirTTY 终稿基线）**（2026-12-07，**已锁定 D1–D5 + N1–N11 全部 16 项决策**）｜**审计基线**：`main` @ `71173fb`（`0.7.0` / Build 28，见 [Base.xcconfig](../Config/Base.xcconfig#L2-L6)）  
> **命名约定**：产品启用全新独立**暂定品牌名 `AirTTY`（Provisional）** — 产品/目录名 `AirTTY`、CLI/Bundle ID/配置/协议前缀 `airtty`、环境变量前缀 `AIRTTY`、共享码前缀 `AT-XXXX-XXXX`（npm 存在邻近包 `airtty-mcp` 黄灯预警，详见第 8.2 节）。所有品牌标识符在 M0 集中收口至 `xcconfig` 与 Go 常量，若 M2 公开前商标/域名核查受阻可低成本机械切换；涉及基线 `71173fb` 既有源码路径、符号与旧协议字面量时保留 `sshmon` / `SSHMon` / `SM-XXXX-XXXX`。  
> **替代声明**：本文正式**统一并取代**仓库内四份过时或冲突的规划文档 — [SSHMON-MASTER-PLAN.md](archive/planning/SSHMON-MASTER-PLAN.md)、[ORCA-INTEGRATION-PLAN.md](archive/planning/ORCA-INTEGRATION-PLAN.md)（**已废弃/归档，不再作为活跃依赖，不进行任何 Orca 集成**）、[SSHMON-ROADMAP.html](archive/planning/SSHMON-ROADMAP.html) 与 [PRODUCT.md](archive/legacy-0.6/PRODUCT.md)。  
> **代码规模基线**：Go 核心 `mesh/` 非测试源码 **50,212 LOC**（106 文件；含 `*_test.go` 共 152 文件 / **73,281 LOC**，Go 1.24 / `quic-go v0.50.0`）；Swift 源码 **693 文件 / 151,024 LOC**（含自定义 `SwiftTerm` **38,899 LOC**）；主仓 Windows 客户端 `windows/src/` 非测试 **45,849 LOC** C#（75 文件；含 `tests/` 共 86 文件 / **48,303 LOC**，.NET 8 WPF）。

---

## 目录

1. [执行摘要与新定位（Executive Summary）](#1-执行摘要与新定位executive-summary)
2. [独立产品能力决策矩阵与洁净室边界](#2-独立产品能力决策矩阵与洁净室边界)
3. [监控退居「伴生亮点」的融合设计（Monitoring as Companion Highlight）](#3-监控退居伴生亮点的融合设计monitoring-as-companion-highlight)
4. [目标系统架构与核心数据模型](#4-目标系统架构与核心数据模型)
5. [关键底座与协议改造清单（源码级精确映射）](#5-关键底座与协议改造清单源码级精确映射)
6. [多端信息架构与核心界面设计](#6-多端信息架构与核心界面设计)
7. [顺序实施路线图（M0–M5，先打差异化护城河）](#7-顺序实施路线图m0m5先打差异化护城河)
8. [商业化、全新品牌重塑与仓库深度治理](#8-商业化全新品牌重塑与仓库深度治理)
9. [核心风险、未验证项与决策清单](#9-核心风险未验证项与决策清单)

---

## 1. 执行摘要与新定位（Executive Summary）

### 1.1 一句话定位、核心价值主张与锁定决策

**新定位：本机优先、跨机原生的终端与 AI 多智能体工作台（Local-First, Cross-Machine Native Terminal & Agent Workbench）。**

- **一个终端，渐进增强，绝不割裂「AI」与「终端」**：在 **AirTTY** 里**没有**“AI 模式”与“普通终端模式”，也没有分离的“AI 任务 Tab”与“普通终端 Tab”。每一个会话 / 窗格**本质上永远是一个 120Hz 原生终端** — 无论里面跑的是 `zsh`、`vim`、`docker logs`，还是 **Claude Code、Codex CLI、Gemini CLI、Antigravity CLI（`agy`）、OpenCode**。当检测到终端内运行了 Agent CLI（通过官方 Hook / SSE / 屏幕探针），**同一个终端**自动浮现状态胶囊、内联审批条、Diff 变更角标与资源微条；退出 Agent 回到 Shell 后控件静默收起，零切换成本。
- **`AirTTY Autopilot` 默认零摩擦编排（“人用 AI，不是 AI 用人”，N8）**：不再把用户变成手动开 5 个 Tab、复制粘贴上下文、连续点 20 次 `y/n` 的“AI 保姆”。输入**一句话自然语言目标**（+ 可选目标节点或 `auto`），简单任务直接开跑，多模块任务先出 **1 张紧凑计划卡**（自动拆分并行/串行子任务 + 落点）一键启动；`airtty-netd` 自动建分支/Worktree、自动把上游摘要 + diff 指针 + 测试输出喂给下游、单测/构建失败自动进行 **2–3 次有界自愈重试**；搭配 **分级自动审批策略引擎**（常规只读/搜索/Worktree/格式化/单测/白名单构建静默放行并审计），**仅在真正高危或产品歧义处打断用户**，最终交付 **1 份统一验收摘要**（一键合并/开 PR）；单个原始终端退为随时可钻入的逃生舱，手动分屏编排完整保留为 Power-User 模式。
- **本机 `This Mac` 一等公民 + 三层零强制安装远程连接（N9）**：打开应用、按 `⌘T` 新建终端或 Worktree 时默认落在 **`This Mac`**；远端主机按网络环境分层渐进，**绝不强迫局域网/公网 SSH 机器预装 Agent** — 局域网/公网/跳板机直接 **零安装 SSH 直连**（Mac 在线时 via SSH `-R` 反向隧道回传审批），局域网双端已装 AirTTY 走 **零服务端 `SMLD` 组播自动发现**，跨局域网/CGNAT 仅需在远端放 **1 个静态 Go 单文件 `airtty-netd`**（零 Node/Python/Docker 依赖），搭配 **1 vCPU / 1 GB RAM** 即可运行的极轻 `airtty-server`。
- **自研主干协议 + 零第三方适配依赖（N7）**：上层 UI、编排、分级自动审批、APNs 与持久化**只消费**自研 **`AirTTY Agent Protocol v1`**（`mesh/proto`），绝不向上泄漏任何厂商 CLI 字段；下层每个 CLI 封装为独立隔离单元（声明式 Manifest + 纯 Go 标准库薄 `AgentAdapter` 直连官方原生接口 + Golden Fixtures 契约测试），**零第三方包装 SDK 或非官方 npm 插件**，并具备 **三级自动降级**（官方阻塞 API → 官方只读事件 → 内置屏幕探针），上游改版绝不弄瘫终端。
- **BYOS 零加价，默认安全审批 & 零历史包袱干净重启（Clean Reboot）**：独立闭源商用产品（暂定不开源），不绑定任何第三方 IDE/ADE Runtime、不转售 Token、不默认 `--yolo` 裸奔；一次性完成独立品牌改名与底层标识符切换（`com.airtty.*`），直接以 `.regular` 主工作台启动；将既有指标/GPU/告警引擎收敛为 **嵌入式遥测条 + 可选边缘审批胶囊 + 资源感知调度防线 + 告警驱动只读排障 Agent**。

| 已锁定决策 | 核心拍板结论 | 对本方案的直接影响 |
| :---: | --- | --- |
| **D1 · 品牌重塑** | **彻底改名**，放弃 `SSH Mon` | M0 趁零历史包袱一次性切换 Bundle ID / App Group / Keychain / URL Scheme / ALPN / 路径 / CLI（详见第 8.2 节） |
| **D2 · 分发轨道** | **方案 A**：macOS Direct 唯一完整工作台 | MAS 明确定位轻量远程伴侣端（不含本地 PTY/Agent 托管），绝不为 MAS 沙盒妥协本机 daemon |
| **D3 · 执行顺序** | **严格顺序 `M0 → M1 → M2 → M3 → M4 → M5`** | M2（跨机 Worktree + Autopilot Lite + 手机锁屏审批 + SFTP 续传）先于 M3（原生 Diff 审查 + PR/CI）交付 |
| **D4 · 干净重启与统一心智** | **零老用户包袱 + 零 AI/终端割裂 + 本机优先** | 删除全部升级兼容/三选一弹窗/“纯运维模式”开关；`This Mac` 置顶，终端与 Agent 统一为单一会话模型 |
| **D5 · 独立产品** | **不做任何 Orca 集成** | 彻底砍掉 `orca.yaml` 导入、`.worktreeinclude` 兼容、Orca CLI 只读适配器；Orca 仅作洁净室竞品基准 |
| **N1 · 暂定品牌名** | **`AirTTY`（Provisional，`airtty` / `AIRTTY`）** | 全文标识符落地为 `AirTTY`；记录 `airtty-mcp` npm **黄灯预警**，M0 集中常量化以支持 M2 前低成本换名 |
| **N2 · 遗留死目录清理** | **方案 A**：打 `archive/pre-vnext-legacy` tag 后删除 | M0 删 `channel-core/`、`watch-agent/`、`experiments/`、`assets/watch/` 并移出 `sshmon-windows/`；保留并重命名 `WatchCatalog.swift` |
| **N3 · 单机悬浮监控窗** | **方案 A**：退役 `FloatingPanelController*.swift` | M1 删除 **491 LOC** 控制器，保留/合并 **80 LOC** `FloatingMonitorPanel` 基类，仅留主工作台 + 1 个可选边缘胶囊 |
| **N4 · M4 编排入口** | **先做后调（Build-First, Tune-Later）** | M1–M3 侧栏零占位；M4 放左栏底部**默认折叠区** + 命令面板/顶栏快捷键与布局开关，可按日用反馈切顶栏 Popover |
| **N5 · 许可协议** | **暂定不开源（Closed-Source / Proprietary）** | 客户端 + `airtty-server` + `airtty-netd` 全栈闭源；自托管分发签名二进制/Docker 镜像 + License Key（个人 ≤ 5 节点免费） |
| **N6 · 首批 Tier-1 CLI** | **全量 5 大 CLI 同步进 Tier 1** | 统一 Go `AgentAdapter` 覆盖 **Claude Code / Codex / Gemini / Antigravity (`agy`) / OpenCode**，拆 **M1a + M1b** 落地 |
| **N7 · 自研主干协议与零依赖适配** | **`AirTTY Agent Protocol v1` + 声明式薄 `AgentAdapter` + 零第三方 SDK** | 严格两层隔离（`AgentEvent` / `ApprovalEnvelope`）；每 CLI 配 Manifest + 纯 Go stdlib 转换器 + Golden Fixtures；ACP 仅为可选底层传输；三级自动降级 |
| **N8 · `AirTTY Autopilot` 与分级自动审批** | **一句话自动编排 + 分级自动审批免守候** | M1a 合入**分级自动审批引擎**（`+0.5w`）；M2 前移 **`Autopilot Lite`**（`+0.5–1w`：拆任务 + 摘要交接 + 2–3 次自愈重试 + 统一验收卡）；M4 聚焦可视化 DAG / 热交接 / AIOps（`-0.5–1w`） |
| **N9 · 三层零强制安装远程连接** | **SSH 零安装 + 局域网 `SMLD` + 跨网单文件 `airtty-netd`** | 局域网/公网/跳板机远程免装（Mac 在线经 SSH `-R` 回传审批）；跨网/NAT 仅装单文件静态 Go 二进制；`airtty-server` 极轻（1 vCPU / 1 GB RAM） |
| **N10 · 零系统网络侵入** | **AI 流量 100% 原生直出，绝不建 TUN / 改系统网络** | 所有 Agent CLI 原生复用宿主网络、系统代理、Clash/sing-box 或企业 VPN（绝不劫持/修改 `HTTP_PROXY`/`HTTPS_PROXY`）；`airtty-netd` 仅承载加密应用层链路，仅 `airtty hook-bridge` 自身 `127.0.0.1` HTTP 客户端绕过代理 |
| **N11 · 暂缓 Windows GUI** | **专注 Apple 端 + Go 核心；`windows/` 移入 Post-M5 Backlog** | `windows/` WPF GUI 保留完整但**冻结**，移出活跃 M5 路线图；**不以 Windows 实机 TUN Bypass 测试阻塞 M0/M1/M2 门控**；100% 聚焦 macOS + iOS/iPadOS + Go `airtty-netd`/`airtty-server`（仅在低成本时顺手保持 `GOOS=windows` 编译通过） |

### 1.2 为什么此前三版规划都不够打？

| 规划版本 | 代表文档 | 核心问题 | 战略后果 |
| --- | --- | --- | --- |
| **旧版（0.4–0.6 时代）** | [PRODUCT.md](archive/legacy-0.6/PRODUCT.md#L3-L10)、[DESIGN.md](archive/legacy-0.6/DESIGN.md#L3-L62) | 定位为“菜单栏悬浮监控工具”，声称不做文件管理、云端同步、服务器 Agent；实际 `71173fb` 早已落地 Mesh、Metal 终端、SFTP、iOS App | 产品叙事天花板极低，客单价受限，且让 5.0 万行非测试 Go 核心（含测试 7.3 万行）与 3.9 万行原生终端引擎被藏在 `28×76 pt` 边缘把手后面 |
| **2026-12-04 版** | [ORCA-INTEGRATION-PLAN.md](archive/planning/ORCA-INTEGRATION-PLAN.md#L8-L10) | 强调“远程开发机优先 + Orca CLI 适配器”，源码判断扎实（准确发现 `pty_sessions.go` 公钥拒接与 Watch 移除） | 缺少本机 Mac 一等体验与独立 Worktree/编排主线，且被外部工具协议牵制，易沦为附属查看器 |
| **2026-12-05 版** | [SSHMON-MASTER-PLAN.md](archive/planning/SSHMON-MASTER-PLAN.md#L8-L14)、[SSHMON-ROADMAP.html](archive/planning/SSHMON-ROADMAP.html#L148-L161) | **顺序严重倒挂**：把前 4–5 个月收窄为“纯单机 Mac 复刻”，把服务器运行位置、SFTP、任务交接、告警触发 Bot 雪藏进候选池；并含 11+ 处（含标题共 12 处功能引用）已禁用的 Apple Watch 僵尸规划、进程内保活物理矛盾、Live Activity 误标“不做” | 在 Electron 免费开源 ADE 最成熟的单机腹地硬碰硬 4 个月，却把自家最值钱的 **Mesh + SSH + BDP SFTP + 12h PTY + 硬件遥测** 护城河锁在仓库里 |

> [!IMPORTANT]
> **v4.1 终稿基线核心纠偏**：既不在「纯本机」和「纯远程」之间二选一，也不在「普通终端」和「AI 模式」之间切开关，更不背负 Orca 互通、老版本迁移与“手动守候 20 次 `y/n`”的摩擦包袱。Day 1 建立统一的 `Node (This Mac | SSH | Mesh | Jump) → Project → Workspace/Worktree → Session(PTY ± Agent)` 模型，以自研 **`AirTTY Agent Protocol v1` + 零第三方依赖薄 `AgentAdapter`（N7）** 覆盖 **5 大主流 Agent CLI**（Claude Code / Codex / Gemini / Antigravity `agy` / OpenCode），提供 **三层零强制安装远程连接（N9）**，并在 **M1a** 即上线 **分级自动审批策略引擎**、在 **M2（第 10–11.5 周）** 首发交付「120Hz 原生多机并行 + **`AirTTY Autopilot Lite` 一句话自动编排（N8）** + 5-CLI 阻塞审批 + 免公网 CGNAT 直连 + 手机锁屏审批/验收摘要 + BDP 高速 SFTP 续传」独立 `1.0` 闭环（`M0–M4` 总计 **`15.5–18 周`**）。

### 1.3 能力权重分配（统一画布，合计 100%）

```mermaid
flowchart TB
    subgraph Shell["产品新外壳: AirTTY 原生多机终端与 AI 工作台 (macOS / iOS / iPad / Windows)"]
        direction TB
        subgraph Core["四大主支柱 — 决定 90% 研发投入与默认 UI 心智 (零模式切换)"]
            direction LR
            subgraph Unified["同一块终端画布: Terminal x Agent 渐进增强 (55%)"]
                direction LR
                P1["P1 · Native Terminal\n权重 25%\n120Hz Metal / CoreText\nDEC 2026 / OSC 133\n6窗格跨机分屏 + 广播"]
                P2["P2 · Agent & Autopilot 增强\n权重 30%\nAirTTY Agent Protocol v1\n5-CLI 零依赖适配 + 3级降级\nAutopilot 一句话编排 + 分级审批"]
            end
            P3["P3 · 三层零强制安装连接\n权重 20%\nSSH 零安装 / SMLD 局域网\n单文件 airtty-netd CGNAT 打洞\n0ms 热迁移 + 12h PTY"]
            P4["P4 · Native SFTP & Preview\n权重 15%\nBDP 滑动窗 / 上传断点续传\n外部 IDE 行号直达自动回传\n一键 localhost 转发预览"]
        end

        subgraph Highlight["伴生亮点层 — 权重 10% (默认收敛, 与终端/Agent 深度融合)"]
            direction LR
            M1["嵌入式遥测微条\nCPU/RAM/GPU/VRAM/Disk"]
            M2["可选边缘审批胶囊\n默认隐藏 / 待拍板亮灯"]
            M3["资源感知调度防线\n健康评分 / 限流 / 跨机交接"]
            M4["告警驱动 AIOps Agent\n只读排障 -> 推手机审批"]
        end
    end

    P1 <-->|"同一 PTY 会话内渐进增强"| P2
    Unified <-->|"跨机 --on node / Multi-Attach"| P3
    Unified <-->|"产物浏览 / Worktree 锚定 / IDE 回传"| P4
    M1 -.->|"底部单行嵌入"| P1
    M3 -.->|"落点评分与过载保护"| P2
    M4 -.->|"AlertEngine -> 只读排查"| P2
    M2 -.->|"全局快捷聚焦"| P3
```

### 1.4 洁净室竞品基准对比（以 `stablyai/orca` 代表 Electron 类 ADE）

> [!WARNING]
> **竞品域名消歧（严禁混引）**：本文仅将 `stablyai/orca`（Stably AI / Lovecast Inc.，YC W22，MIT License）作为 Electron/WebSocket-relay 类开源 ADE 的**外部形态与性能基准**，**不做任何运行时集成或配置兼容**。其官方域名为 `onorca.dev` / `orca.dev` / `itsorca.dev`；搜索引擎中出现的 **`aiorca.dev`** 为无关的 Godot 引擎 AI 插件。下文引用的公开社区计数（约 `157k–159k` stars / `10.2k–10.3k` forks / `930+` contributors，滚动至 `v1.4.277–v1.4.280`，Issue 超 `#56517`）来自 2026-12 公开检索摘要，实时状态 caveat 见第 9.2 节。

| 维度 | Electron 类开源 ADE 标杆（`stablyai/orca`） | `AirTTY` 独立原生架构（实证底座 + 改造） | 关键差异与胜负手 |
| --- | --- | --- | --- |
| **开源/商业** | MIT 开源，BYOS 零加价；官方 Relay 可自托管 | **暂定全栈闭源商用（Proprietary，N5 锁定）**，BYOS 零加价；本机强免费 + 跨机 Mesh/中继/推送/团队 Pro 付费；自托管提供签名二进制/Docker 镜像 | 绝不靠转售 Token 赚钱；靠原生性能、5-CLI 统一审批与免运维多机网络收费 |
| **桌面端渲染** | Electron 45.4.1 + React + `@xterm/xterm` WebGL + Monaco + Chromium WebView | 原生 Swift 6 / SwiftUI + AppKit + 自定义 120Hz **Metal** `SwiftTerm`（linear sRGB、行级 GPU 缓存、连字） | 对照公开 Issue：多 Agent 曾现 **13–14 GB RAM**（`#16038`，历史实证、已通过有界 git 调度器修复）、**47.5s 主线程挂起**（`#53209`）、同步 SQLite 锁死（`#56513`）、$O(n^2)$ 内存泄漏（`#15241`）、Windows 输入卡顿（`#51338`） |
| **移动端渲染** | React Native / Expo + 嵌入式 `TerminalWebView`（非原生） | 原生 SwiftUI + **CoreText** `CTLine` 640 行 LRU 缓存 + 完整 `UITextInput` IME + 120Hz 惯性滚动 | 避开非 Wi-Fi 滚动掉帧（`#23595`）、切 Tab 后 TUI 乱码（`#12047`）；手机还可独立直连裸 SSH 主机 |
| **远端穿透网络** | 纯出站 WebSocket 中继 + X25519 E2EE；**无 P2P NAT 打洞** | Go `airtty-netd` Ed25519 mTLS QUIC + 双端口 STUN + **Birthday-Paradox CGNAT 打洞** + 多区域 `SMUR` UDP/WSS 中继 + **0ms `ResumableStream` 热升级** + 零服务端 `SMLD` 局域网发现；`airtty-server` 极轻（**1 vCPU / 1 GB RAM**） | 避开有 LAN 仍走 Relay（`#56080`）、IP 变更不刷新（`#48680`）、配对监听 `0.0.0.0`（`#36632`）、切后台恢复 ~30s（`#30498`）、5G 重连循环（`#26488`） |
| **远端部署摩擦** | 需在远端跑 Node + 原生编译 `node-pty` | **三层零强制安装架构（N9）**：① 局域网/公网/跳板机 **零安装** `sshd + tmux`（Mac 在线 via SSH `-R` 回传审批）；② 局域网双端 `SMLD` 零服务端直连；③ 跨网/NAT 仅装单文件静态 Go `airtty-netd`（**零 Node/Python/Docker 依赖**） | 彻底消灭 `node-pty` 路径报错（`#20386`）、`ProxyCommand` 卡死（`#38636`）与双份本地 runtime 内存（`#52299`） |
| **文件传输 SFTP** | RPC 同步分片，无原生 SFTP 栈 | 原生 SFTP v3 + `limits@openssh.com`（256 KiB chunk）+ **2.5× BDP 滑动窗（最高 8 MiB / 128 并发）** + 上传/下载双断点续传 + QuickLook + 外部 IDE 保存自动回传 | 碾压同步 RPC 大文件上传 **~1 MB/s**（`#41199`）、SSH 模式缺下载按钮（`#4951`）、远端文件树卡顿（`#7955`） |
| **终端与 Agent 心智** | 偏向独立 AI 工作流与多视图切换 | **零割裂统一终端 + `AirTTY Autopilot`（N8）**：默认一句话目标自动拆解、交接与验收（单终端为逃生舱）；普通 Shell 与 Agent CLI 共用同一树、同一窗格、同一快捷键，检测到 Agent 自动渐进增强 | 既消除“切模式”割裂，又消除“手动伺候多个 AI Tab”的保姆负担 |
| **协议隔离与适配** | 直接耦合部分厂商 CLI / 插件生态 | **自研 `AirTTY Agent Protocol v1`（N7）**：严格两层隔离 + 声明式 Manifest + 纯 Go stdlib 薄 `AgentAdapter`（**零第三方 SDK/npm 插件**）+ Golden Fixtures 契约测试 + **3 级自动降级** | 上游 CLI schema 改版只改单个隔离文件，永不破坏核心引擎或弄瘫终端 |
| **Worktree 与编排** | 行业成熟形态（声明式配置、Sleep/Close、HTTP Hook、`--json` CLI、DAG/Gate、行级 Diff 批注） | 当前薄弱（仅 Server-centric 终端 + 屏幕启发式探针） | **核心补课与前移超越区**：M2 前移 **`Autopilot Lite`**（一句话拆任务 + 上游摘要/diff 自动交接 + 2–3 次自愈重试 + 统一验收摘要），M4 补全可视化跨机 DAG 与 AIOps Bot |
| **硬件遥测与调度** | 缺失系统级 CPU/RAM 状态栏与跨机负载摘要（社区催更 `#56030`、`#56517`、`#39010`） | 跨平台 `SM2` 1Hz 指标（CPU/RAM/GPU/VRAM/MemoryPressure/Disk/Temp/Processes/Docker）+ `SnapshotPool` + `AlertEngine` | 天然补齐行业空白：底部微条 + 多机落点评分 + 告警触发只读排障 Agent |
| **默认安全姿态** | 曾默认 `--dangerously-skip-permissions` / `--yolo`（引发 `#5385`/`#9963`），权限状态多处丢失（`#23387`/`#23853`/`#38093`） | **Approve-first + 分级自动审批策略引擎（M1a，N8）** + `NodeSelfPolicy` 防服务端提权 + 跨端阻断审批 | **安全与免守候兼得**：常规只读/搜索/格式化/单测自动放行并审计，告别点 20 次 `y/n`；仅高危动作（`git push`/破坏性 `rm`/部署/密钥）推 Mac 胶囊 / iPhone 锁屏 |
| **产品边界克制度** | 巨石 IDE 趋势：内置 Monaco + Chromium Design Mode + 插件 Worker | 聚焦 **统一终端 × Autopilot 编排 × Mesh × SFTP**；深度编辑交给用户已有的 Cursor/VS Code/Zed/Xcode | 保持极低内存、高帧率与单人/小团队可持续维护面 |

### 1.5 三层零强制安装远程连接总览（N9 锁定）

**核心原则**：绝不强制用户在每台服务器上安装重型 Agent 才能用 AirTTY — 按网络拓扑三层渐进，用到哪层才引入哪层（架构细节见第 4.1.1 节，源码映射见第 5.2.1 节）：

| 连接层级 | 适用场景 | 远端安装要求 | 核心已获能力 | 诚实边界说明 |
| :---: | --- | --- | --- | --- |
| **Tier 1 · SSH 直连** | 局域网 / 公网 IP / 跳板机（最多 16 跳） | **远程【零安装】**（仅需 OS 内置 `sshd`） | 原生 120Hz 终端、BDP SFTP、端口转发、零 Agent Linux 遥测、经 `tmux` 托管远程 Agent CLI；**Mac 在线时经 SSH `-R` 反向隧道回传远端 Agent Hook 审批** | 无 NAT 穿透；无 0ms `PEER_PTY` 热迁移；**Mac 休眠/合盖后无法接收离线 APNs 或续跑 Autopilot** |
| **Tier 2 · 局域网 `SMLD`** | 同局域网 / Wi-Fi 双端均已装 AirTTY | 零额外配置（复用桌面内置 `airtty-netd`） | **零服务端 `SMLD` 组播自动发现**（[lan_discovery.go](../mesh/netd/lan_discovery.go#L20-L39)）：免填 IP、免开 `sshd`、免公网服务器，`<50ms` 建立 Ed25519 mTLS QUIC 直连 | 仅限同一 L2 / 局域网段 |
| **Tier 3 · 跨网 `airtty-netd`** | 跨局域网 / 家庭宽带 NAT / 公司内网 / CGNAT | 桌面端随 AirTTY GUI 内置；无头 Linux / NAS / GPU 机仅装 **1 个静态 Go 单文件**（**零 Node / Python / Docker 依赖**） | CGNAT P2P 打洞、0ms 中继热升级、零 `sshd` 12h `PEER_PTY`、GPU/VRAM 遥测、**Mac 合盖后离线 Autopilot 续跑**、直连推送 APNs 锁屏审批 | 需运行单文件守护进程（`systemd --user` / LaunchAgent / Windows Service） |

> [!NOTE]
> **`airtty-server` 极轻架构承诺**：单文件 Go 二进制 + SQLite（个人自托管）/ MySQL（托管或 Team）；**仅负责**鉴权、信令 WS、双端口 STUN、APNs 推送、轻量事件收件箱与仅在对称 NAT 阻断 P2P 时触发的兜底 E2EE 中继 — **终端与 SFTP 流量默认 P2P 直连**，一台 **1 vCPU / 1 GB RAM** 主机即可稳定承载。

**零系统网络侵入 / AI 流量原生直出硬约束（N10 锁定）**：
- **Agent CLI 100% 原生出网**：所有 Agent CLI 均直接走所在宿主机的原生网络、系统代理、Clash / sing-box 或企业 VPN，**绝不劫持、覆写或清空** `HTTP_PROXY` / `HTTPS_PROXY` 等环境变量。
- **绝不修改操作系统网络栈**：AirTTY **永不**创建系统级 TUN / 虚拟网卡，**永不**修改 OS 路由表、DNS、系统代理或防火墙规则（[tun_bypass.go](../mesh/netd/tun_bypass.go) / [tun_bypass_windows.go](../mesh/netd/tun_bypass_windows.go) 仅为只读物理网卡探测与 `airtty-netd` 自身 P2P UDP 打洞 socket 绑定，用于与 Clash/sing-box TUN 和平共存）。
- **`airtty-netd` 严格应用到应用边界**：仅承载加密的 app-to-app 链路 — PTY、SFTP、Hook 审批与事件、遥测快照及用户显式配置的单端口转发，不转发宿主通用上网或模型 API 流量。
- **回环回调防代理误劫持**：仅 `airtty hook-bridge` 自身的 `127.0.0.1` 本地 HTTP 客户端显式禁用 `http.ProxyFromEnvironment`，确保本地审批回调不被用户代理拦截，且**绝不篡改** Agent CLI 进程环境变量。

---

## 2. 独立产品能力决策矩阵与洁净室边界

### 2.1 全量能力决策矩阵（独立构建 / 差异化超越 / 延后 / 坚决不做）

| 能力域 | 行业典型形态（如 Orca 等 ADE） | 决策 | `AirTTY` 独立实现策略 / 不做的硬理由 | 目标阶段 |
| --- | --- | --- | --- | --- |
| **仓库级声明配置** | 仓库根配置文件（setup/archive hook、默认分支、未跟踪文件复制规则） | **独立自研** | 定义自有单一规范文件 **`airtty.yaml`**（`defaultBranch`、`defaultAgent`、`copyFiles`、`apfsCloneDirs`、`hooks.setup`/`archive`、`gateRemovalOnArchiveHook`、**`autoApproval` 分级策略规则**与 **`autopilot` 默认重试/启动参数**）。**不做 `orca.yaml` 导入或 `.worktreeinclude` 兼容**；首次信任前须展示命令与 `autoApproval` 放行原文并记录 SHA-256（防恶意仓库 RCE / 扩大白名单）。 | M1a（策略）/ M2（全量） |
| **Worktree 生命周期** | 创建面板、Sleep 休眠 vs Close 销毁、父子 worktree 谱系、归档钩子门控 | **原生差异化超越** | 独立实现 Sleep/Close 语义与父子谱系；**超越点**：`This Mac` 利用 **APFS `clonefile(2)`** 零拷贝加速 `node_modules`/构建缓存，远端经 SSH/`airtty-netd` 原生创建 `git worktree`，同一棵侧栏树统一管理。 | M2 |
| **Agent 状态集成与协议** | PTY + OSC + 本地 HTTP Hook Server | **原生差异化超越** | **自研主干协议 + 零第三方依赖（N6 + N7）**：上层仅消费 `mesh/proto` 的 **`AirTTY Agent Protocol v1`**（`AgentEvent` & `ApprovalEnvelope`）；下层每 CLI 封装为独立隔离单元（声明式 Manifest + **纯 Go stdlib 薄 `AgentAdapter` 直连官方原生接口，严禁 `@opencode-ai/plugin` 等第三方 SDK/插件** + Golden Fixtures 契约测试），覆盖 **Claude Code / Codex / Gemini / Antigravity (`agy`) / OpenCode**，并内置 **3 级自动降级**（官方阻塞 API → 官方只读事件 → 共享 `TerminalScreenActivityProbe` 屏幕探针）（详表见第 5.3 节）。 | M1（M1a/M1b） |
| **CLI-first 自描述契约** | 全命令 `--json` 单行输出 + 内嵌 CLI 技能文档 | **独立自研** | 打造 `airtty` CLI（Go 编译复用 `airtty-netd` 控制面），全部子命令支持 `--json`（紧凑单行 NDJSON）与 `--full`；内嵌 `airtty skills get cli` / `orchestration`，杜绝 Agent 读到过期文档。 | M2 / M3 / M4 |
| **双端协议版本握手** | 桌面/移动端协议版本协商 + 不兼容显式阻断页 | **独立自研** | 在 `mesh/proto` 引入 `ProtocolVersion` / `MinCompatibleProtocolVersion` 与服务端协商；App Store 审核延迟导致双端版本错位时，显式阻断或优雅降级而非静默损坏状态。 | M1 |
| **多 Agent 编排原语** | 同题 Fan-out / Race、单向 `send`、`Run / Dispatch / Decision Gate` DAG | **原生差异化超越** | **N8 前移默认体验**：M2 交付 **`AirTTY Autopilot Lite`**（一句话目标 → 简单直跑 / 多模块 1 张紧凑计划卡 → 自动建 Worktree → 上游摘要+diff+测试结果自动交接 → **2–3 次有界自愈重试** → 1 份统一验收摘要推手机），并保留 `TerminalSplitContainer`（6 窗格）+ `⌥⌘I` 广播竞赛作 Power-User 模式；M4 深化完整**可视化跨机 DAG 图**、热交接与定时/Webhook/告警驱动 AIOps Bots。 | M2（Autopilot Lite + 竞赛）/ M4（可视化 DAG） |
| **审批安全模型** | 常见全局/默认 YOLO 跳过确认 | **原生差异化超越** | **坚决不默认 YOLO，亦不折磨用户点 20 次 `y/n`（N8）**。改为「默认 Approve-first + **分级自动审批策略引擎（M1a）**（只读/搜索/Worktree/格式化/单测/白名单构建静默自动放行并记审计日志）+ 仅高危/产品歧义动作推 Mac 胶囊 / iPhone 锁屏 1 秒阻断审批」，在安全与免守候间双赢。 | M1a–M2 |
| **Diff 评审与批注** | 行级评论批量回传 Agent + PR 合并 Diff 视图 | **原生差异化超越** | 放弃 Monaco，用原生 Swift 虚拟化 Diff 视图实现统一/分栏 Diff + 行级批注卡片 + 一键打包回传给当前会话 Agent（无缝承接 `Autopilot` 统一验收摘要合并 Diff）；持久化至 `WorkspaceStore.sqlite`。 | M3 |
| **CI 检查轮询** | 可见性感知 + 指数退避轮询 PR Checks | **独立自研** | 通过 `gh` CLI 或 GitHub API 仅在工作区可见时自适应退避轮询 PR Checks，失败一键生成修复 Turn 发回终端会话。 | M3 |
| **远端 Runtime 与传输** | 远端 Node + `node-pty` + WebSocket Cloud Relay | **原生差异化超越** | **三层零强制安装架构（N9）**：Tier 1 零安装 `sshd + tmux`（含 SSH `-R` 反向审批隧道）；Tier 2 局域网 `SMLD` 零服务端发现；Tier 3 单文件静态 Go `airtty-netd`（Unix PTY + Windows ConPTY，**零 Node/Python/Docker 依赖**）+ CGNAT 打洞 QUIC + `ResumableStream`。 | M1–M2 |
| **文件浏览与传输** | RPC 文件树 + 拖拽上传 | **原生差异化超越** | 复用现有 BDP 自适应 SFTP + QuickLook + Finder `NSFilePromiseProvider` + 外部 IDE 行号直达自动回传；补齐上传断点续传与本机 `LocalFileProvider`。 | M2 |
| **配额追踪与自动切号** | OAuth / RPC 限额读取 + 警告 chip + 自动切号 | **显式延后** | M3 先做轻量配额/上下文余量显示（仅通过官方公开 CLI/Hook/RPC 字段，避免脆弱爬虫）；多账号自动切号延后至 M5（需评估各厂商 ToS 风险）。 | M3（显示）/ M5（切号） |
| **结构化聊天模式** | `stream-json` / `app-server` / ACP 原生 Chat UI | **显式延后** | Chat UI 与交互式 PTY 双轨维护成本极高且天然制造“模式割裂”。M1–M4 坚定以 **120Hz 原生终端 + 渐进式状态/审批条 + Autopilot 计划/验收卡** 为唯一交互面；`gemini --acp`、`agy acp`、`opencode acp` 作为厂商二进制原生内置的开放 stdio JSON-RPC 接口，**仅作为 `AirTTY Agent Protocol v1` 背后的可选底层传输**（绝非核心耦合），M5 可低成本评估可选只读结构化视图。 | M5 |
| **自动化 Bot 与记忆** | Slack/Linear 连接器 + `SOUL.md` / `MEMORY.md` | **显式延后（先做 AIOps）** | M4 先落地最高差异化的 **Webhook + 监控告警驱动只读排障 Bot**（平面 `SOUL.md`/`MEMORY.md` 模板 + 飞书/Slack/钉钉出站通知）；双工 Slack/Linear 聊天机器人延后至 M5。 | M4（AIOps）/ M5（连接器） |
| **一次性沙箱 VM** | Ubuntu VM 隔离运行 Agent | **显式延后** | 延后至 M5+ 作为可选 `Node` 后端（macOS 优先评估 Apple `Virtualization.framework` / Docker / Devcontainer）。 | M5+ |
| **重型内置代码编辑器** | 完整 `monaco-editor`（VS Code 引擎） | **坚决舍弃** | 理由：嵌入 Monaco 必须引入 WebView/Chromium，直接摧毁原生低内存护城河；且已有 [SFTPExternalEditManager.swift](../App/macOS/SFTP/QuickLook/SFTPExternalEditManager.swift#L20-L155) + [SFTPExternalEditManager+EditorLineJump.swift](../App/macOS/SFTP/QuickLook/SFTPExternalEditManager+EditorLineJump.swift#L14-L51)（已支持 Cursor / VS Code / VS Code Insiders / Zed / Windsurf / Sublime Text 4 行号直达与保存自动回传）。仅保留现有 ≤512 KiB 轻量行内纯文本应急编辑。 | 永不做 |
| **Chromium Design Mode** | 内嵌浏览器 DOM 点选 + CSS 提取 + 元素截图 | **坚决舍弃** | 理由：引入嵌入式浏览器引擎会带来 GB 级 RAM 与安全补丁负担，偏离终端/多机核心；已有 `localhost` 一键临时端口转发（macOS 唤起系统浏览器、iOS 内置 `SFSafariViewController`），足以覆盖 dev server 预览。 | 永不做 |
| **早期插件市场与 Worker** | 第三方 JS 插件执行 + 面板 iframe + 插件商店 | **坚决舍弃（早期）** | 理由：单人/小团队维护插件宿主 API、沙盒安全与破坏性版本兼容极易失控，且插件分发链易衍生额外运维问题（如嵌套插件安装触发 Git 下载上限 `#55994`）；用 **自描述 `--json` CLI + Skills Markdown + Webhook + `airtty.yaml` Hooks** 即可覆盖 90% 自动化扩展需求。 | 永不做（M5 前） |

### 2.2 独立产品配置原则与洁净室版权边界

依据已锁定的 **D5（独立产品，不做 Orca 集成）**，明确三条硬边界：

1. **零外部 Runtime / 协议绑定**：
   - 不开发、不维护 `orca.yaml` 导入器、`.worktreeinclude` 兼容层或 Orca 只读 CLI 发现适配器；
   - 不读取、不接管任何第三方 ADE 的数据库或 `node-pty` 进程；[ORCA-INTEGRATION-PLAN.md](archive/planning/ORCA-INTEGRATION-PLAN.md) 在 M0 正式归档废弃。
2. **自有唯一声明式配置 `airtty.yaml`**：
   - 仅用**单个仓库根目录文件** `airtty.yaml`（完整 schema 见第 5.4 节）统一描述 `defaultBranch`、`defaultAgent`、`copyFiles`、`apfsCloneDirs`、`setup`/`archive` 生命周期钩子、**`autoApproval` 分级自动审批规则**与 **`autopilot` 默认重试/自动启动参数**，减少碎片 dotfile；
   - 未提供 `airtty.yaml` 的仓库零配置开箱即用（自动识别 `git symbolic-ref` 默认分支，沿用内置安全默认自动审批策略直接创建 Worktree 或启动普通终端）。
3. **洁净室知识产权边界**：
   - 本方案仅以 `stablyai/orca` 等公开 ADE 产品（MIT License）作为**工作流形态与性能基准的洁净室参考**，全部代码由 Swift 6 + Go 从本仓库既有底座原生编写，**严禁复制**任何第三方项目的 TypeScript/Electron 源码、正则表达式、JSON Schema 源码、UI 素材或提示词文本；
   - 即使在 **N5 闭源专有二进制分发**模式下，也必须在 `THIRD_PARTY_NOTICES.md`、App Bundle 关于页及对应文件头完整保留全部第三方依赖（如 `SwiftTerm` MIT、Go module 及 `mesh/web` 依赖）的原作者版权与许可文本。

---

## 3. 监控退居「伴生亮点」的融合设计（Monitoring as Companion Highlight）

### 3.1 干净重启默认行为（零老用户兼容包袱）

依据 **D4（Clean Reboot，不背老用户迁移包袱）**，**彻底删除** `servers.v1` 旧版 `stripVisible` 升级保留分支、首次启动“三选一模式弹窗”以及“纯菜单栏运维模式 / 隐藏 AI 区块”双轨开关，全部代码路径直切唯一默认体验：

| 现状（`71173fb` 监控优先） | 精确源码位置 | vNext 唯一默认行为（工作台优先） | 清理动作（零兼容分支） |
| --- | --- | --- | --- |
| `Info.plist` 设置 **`LSUIElement = true`** 隐藏 Dock 图标 | [macOS-Info.plist](../Config/macOS-Info.plist#L25-L26) | 改为 **`<false/>`**（或直接移除该 key） | ⚠️ *v2.0 遗漏点补齐*：不改 plist 仅改代码会在冷启动闪现无 Dock 态 |
| macOS 代码硬设 `.accessory` 隐身启动 | [ApplicationDelegate.swift](../App/macOS/App/ApplicationDelegate.swift#L84) | 固定 **`.regular`** 启动，直接打开主 `WorkbenchWindow` | 不提供切回 `.accessory` 的双模式开关；保留顶部状态栏快捷图标用于快速看审批 |
| 启动只弹边缘监控把手（`stripVisible = true`） | [AppModel.swift](../App/macOS/App/AppModel.swift#L28) / [AppModel+PanelsAndAppearance.swift](../App/macOS/App/AppModel+PanelsAndAppearance.swift#L40-L51) | `stripVisible` 默认 **`false`**，边缘审批胶囊按需通过快捷键/菜单开启 | 不做 `servers.v1` 旧偏好保留，不弹“切换新工作台”引导弹窗 |
| 独立单机悬浮监控窗 + 多机条 + 主工作台**三套窗口并行**（1,282 LOC） | [FloatingPanelController.swift](../App/macOS/MonitorPanels/Panels/FloatingPanelController.swift#L6-L20)、[MultiHostStripController.swift](../App/macOS/MonitorPanels/Panels/MultiHostStripController.swift#L7-L12) | **仅保留 `WorkbenchWindow` + 1 个可选边缘审批胶囊**（N3 已锁定） | **M1 退役**每主机独立 `FloatingPanelController*.swift`（**491 LOC**）；**保留/合并**基类 [FloatingMonitorPanel.swift](../App/macOS/MonitorPanels/Panels/FloatingMonitorPanel.swift)（**80 LOC**）供 `DockPanel` 继承 |
| 工作区左列默认展开 `PanelView` 监控（`monitorCollapsed = false`） | [WorkspaceWindowController.swift](../App/macOS/Fleet/Windows/WorkspaceWindowController.swift#L24) | 默认 **`monitorCollapsed = true`**；监控详情迁入右侧伴侣抽屉 `遥测` Tab | 左栏彻底归还给 `待处理 + This Mac & 远端节点/工作区/终端树` |
| 打开终端或 SFTP 强制拉起持续 SSH 监控采集 | [AppModel+WorkspaceSessions.swift](../App/macOS/App/AppModel+WorkspaceSessions.swift#L197-L199) | **解除强耦合**：Mesh 节点复用 `PEER_METRICS` 低频按需拉取；裸 SSH 节点仅在点击底部微条“开启实时指标”或启用告警规则时才建立采集流 | 保留单节点级按需开关，消除连一次 SSH 就开两条后台通道的开销 |
| iOS 默认首页为 `服务器` 监控列表 | [MobileAppModel.swift](../App/iOS/MobileAppModel.swift#L30) | 默认首页为 **`待处理`（Inbox）**，空态下方直接展示**最近活跃终端**快速续接 | 不做双人格启动页开关；统一 4-Tab 平铺结构（见第 6.2 节） |

### 3.2 四种高价值「监控 × 终端/Agent」融合形态

直接填补 Electron 类 ADE 长期缺失的系统遥测空白（如社区高频诉求 `#56030` 底部 CPU/RAM 状态栏、`#56517` 跨机负载摘要调度、`#39010` 脱离终端的子进程追踪）：

#### ① 终端底部嵌入式节点 / 进程资源条
- 复用并升级 [CollapsedMonitorTelemetryStrip.swift](../App/macOS/Terminal/Views/CollapsedMonitorTelemetryStrip.swift#L5-L128) 与 [TerminalBottomStatusBar.swift](../App/macOS/Terminal/Views/TerminalBottomStatusBar.swift#L38-L52)，保持 [WorkspaceTerminalColumnHost.swift](../App/macOS/Fleet/Workspace/WorkspaceTerminalColumnHost.swift#L6-L69) 的 `.equatable()` 隔离，确保 1Hz 刷新**零穿透**到 Metal 终端渲染树。
- 展示字段（数据源来自 `PEER_METRICS` `SM2` 帧，见 [metrics.go](../mesh/netd/metrics.go#L1)）：
  `[节点名 · P2P 4ms]  CPU 38% ▁▃▄  RAM 21/32G (压力: 正常)  GPU 72% · VRAM 18/24G  Disk 剩余 142G  Temp 64°C`
- 悬停 popover 展示 Top 5 进程与容器（含 **脱离 PTY 进程组** 的子进程：Linux 通过 cgroup / `AIRTTY_SESSION_ID` 环境变量过滤，macOS 通过 `DirectProcesses` + 进程组树），仅在有确切映射时显示“本会话占用”，绝不伪造归因。
- 阈值着色：CPU ≥ 85% / RAM ≥ 90% / VRAM ≥ 92% / Disk 剩余 < 10 GiB 自动切琥珀/铜色预警；点击展开右侧 `遥测` 抽屉。

#### ② 可选边缘极简把手 + AI 待拍板聚合胶囊
- 复用 HEAD `71173fb` 已瘦身的 `28×76 pt` 边缘把手（[MonitorDockEdgeLayout.swift](../Packages/SSHMonKit/Sources/SSHMonCore/Layout/MonitorDockEdgeLayout.swift#L3-L32)、[MonitorEdgeDockView.swift](../App/macOS/MonitorPanels/Dock/MonitorEdgeDockView.swift#L7-L85)、[MonitorDockEdgeController.swift](../App/macOS/MonitorPanels/Panels/MonitorDockEdgeController.swift#L5-L179)），默认隐藏；收起态保持 `mountsDrawer = false` 零 SwiftUI 后台刷新。
- **双态升级**：
  - 平常态：灰/中性色微把手（显示活跃会话数 / 在线节点数），支持设为「仅在有待审批或告警时浮现」。
  - **待拍板态**（`TerminalApprovalRegistry.shared.entries.count > 0`，见 [TerminalApprovalRegistry.swift](../App/macOS/Terminal/Session/TerminalApprovalRegistry.swift#L22-L24)）：因常规只读/格式化/单测已由 **分级自动审批策略引擎（N8）** 静默放行，胶囊**仅在真正高风险审批、产品歧义拍板、`Autopilot` 自愈重试耗尽或关键告警时**亮琥珀色脉冲 + 复用 [AIApprovalActionBadge.swift](../App/macOS/MonitorPanels/Dock/AIApprovalActionBadge.swift#L7-L68) 展示高信噪比数字；悬停 65ms 展开的抽屉**顶部置顶待审批卡片（支持原地允许/拒绝/聚焦精确分屏窗格）**，下方折叠显示节点健康摘要。
  - 菜单栏 [ApplicationDelegate+StatusBar.swift](../App/macOS/App/ApplicationDelegate+StatusBar.swift#L84) 同步置顶待审批快捷动作与运行中会话数（含 IOPM 防休眠提示：“因 N 个活跃会话保持唤醒”）。

#### ③ 资源感知调度与过载防线
- **节点健康评分 `NodeDispatchScore`（0–100）**：复用 [snapshots.go](../mesh/server/snapshots.go#L151) 的内存 `SnapshotPool` 与直连 `SM2` 指标，在新建工作区、Fan-out 竞赛或 CLI `airtty ws create --on auto` / `airtty dispatch create --on auto` 时计算：
  - 硬门槛拦截（返回 `blocked_reason`，需用户强制覆写才允许启动）：目标盘可用空间 `< 5 GiB`（或 `< 5%`）、可用内存 `< 1.5 GiB` / macOS `MemoryPressure == critical`、节点已达用户设定的 `maxConcurrentAgents`（默认 `min(cpuCores / 2, 6)`）。
  - 综合排序分：`0.30 × (1 - cpuLoadRatio) + 0.30 × freeMemRatio + 0.20 × freeDiskScore + 0.10 × gpuHeadroom + 0.10 × latencyScore`（带 `--gpu` 标签时将 GPU/VRAM 权重提至 `0.50`，其余 4 项按原比例缩放至合计 `0.50`：CPU `0.17` / RAM `0.17` / Disk `0.11` / Latency `0.05`）。
- **运行期防爆防线**：当正在跑多个 Worktree 的节点连续 30s 触发内存压力/Swap 激增或磁盘骤降时，自动弹出非破坏性横幅，推荐一键 **Sleep 最久未活跃的闲置 Worktree**（保留 resume record）或 **暂停下一批待派发 DAG 任务**。
- **合盖前 / 长任务跨机交接提示**：`This Mac` 电量低于 20% 未插电、或 Agent / `Autopilot` 会话持续运行 > 30 分钟且检测到高分常在线远端节点（Tier 3 已装 `airtty-netd`）时，提示「一键交接到 `dev-linux-01`」（推送临时分支/patch + 携带对话摘要与 `git status` 在目标节点新建 Worktree 离线续跑）。

#### ④ 告警驱动 AIOps 排障 Agent（严格只读 + 审批隔离）
复用现有 [alerts.go](../mesh/server/alerts.go#L23-L130)、[AlertEvaluator.swift](../Packages/SSHMonKit/Sources/SSHMonShared/AlertEvaluator.swift#L3-L104) 与 [MonitorDockAlertEvaluator.swift](../App/macOS/MonitorPanels/Dock/MonitorDockAlertEvaluator.swift#L5-L40)：

1. **触发与严格去重**：
   - 继承 `AlertEngine` 迟滞（`recoveryDelta = 5`）、连续样本 `3`、冷却 `300s`；额外增加 **`triageCooldown = 30m`** 与去重键 `(nodeID, metricKind, activeIncidentID)`，单节点同时最多 **1** 个自动排障会话，且设有每日 Token/次预算上限（默认自动触发关闭，需显式开启；手动点“派 Agent 排查”随时可用）。
2. **双层权限隔离（零信任不降级）**：
   - 节点必须在本地签名的 `NodeSelfPolicy`（[models.go](../mesh/proto/models.go#L205-L217)）中显式开启 `AllowReadOnlyTriageAgent: true`，防止服务端被控后远程向节点注入排障命令。
   - 排障 Agent 默认运行在 **只读受限工具集**（仅放行白名单诊断命令：`ps`/`top`/`free`/`df`/`du`/`ss`/`journalctl -n 200`/`docker ps`/`docker logs --tail 200`/`dmesg -T`/`systemctl status`/`nvidia-smi`；**禁止** `rm`/`kill`/`systemctl restart`/`docker rm`/写文件/网络外联）。
3. **闭环输出与人工审批**：
   - Agent 在 ≤ 90s / ≤ 8 轮工具调用内产出结构化诊断卡：`现象摘要` + `关键日志证据` + `疑似根因（置信度）` + `建议修复命令（标明风险等级）`。
   - 脱敏摘要经 APNs 推送至 iPhone / macOS 通知中心；若用户同意执行修复命令，**必须经独立的 Ed25519 签名审批**后，在显式打开的交互式终端 PTY 中执行并全程留痕审计。

---

## 4. 目标系统架构与核心数据模型

### 4.1 端到端系统架构图

```mermaid
flowchart TB
    subgraph Clients["多端原生客户端"]
        Mac["macOS Direct App - D2 主推\n(Swift 6 / Metal SwiftTerm)\n唯一完整工作台 + 可选边缘胶囊"]
        MacMAS["macOS MAS App - D2 轻伴侣\n(App Sandbox 轻控端)\n仅出站 SSH/Mesh, 无本地 PTY"]
        iOS["iPhone / iPad App\n(Swift 6 / CoreText)\nInbox + 统一终端 + 灵动岛 + SFTP"]
        Win["Windows App (windows/)\n(.NET 8 WPF / 45.8k LOC)\n阶段对齐 M5"]
        Web["Web Admin (mesh/web)\n(Vue 3.5 + Pinia)\n账户/设备/分享/审计/计费"]
    end

    subgraph LocalDaemon["本机 This Mac 独立常驻守护进程 (脱离 GUI 存活)"]
        NetdL["airtty-netd (Direct: SMAppService.agent)\nUnix socket: ~/Library/.../AirTTY/run/c.sock\nMulti-Attach PTY + Git/Worktree + Autopilot\nTiered Auto-Approval Policy Engine"]
        ProtoL["AirTTY Agent Protocol v1 (mesh/proto)\nAgentEvent & ApprovalEnvelope (零厂商字段泄漏)"]
        HookL["隔离 AgentAdapter 单元 (零第三方 SDK)\nManifest + Go stdlib 薄转换器 + Golden Fixtures\n3级降级: 官方阻塞 -> 只读事件 -> 屏幕探针"]
        CliL["airtty CLI (autopilot / --json / skills get)"]
        AgentsL["Local Terminal & 5-CLI Agents\nzsh / Claude / Codex / Gemini / agy / OpenCode"]
        NetdL <--> ProtoL
        ProtoL <--> HookL
        CliL <--> NetdL
        AgentsL -->|"官方原生 Hook / SSE / stdio"| HookL
        NetdL <-->|"PTY stdin/stdout"| AgentsL
    end

    subgraph MeshPlane["极轻 Mesh 控制面 (1 vCPU / 1 GB RAM · 默认 P2P 直连)"]
        Server["airtty-server (单文件 Go + SQLite/MySQL)\nAuth/WebAuthn/2FA + Signal WS\nDual-Port STUN (:3478/:3479)\nLightweight Session Event Inbox + Webhook\nNotification Outbox"]
        Relay["多区域无状态兜底中继\nSMUR UDP (:3480) + WSS /relay\n(仅对称 NAT 触发, 零知识 E2EE)"]
        APNs["APNs HTTP/2\nAI_APPROVAL / HIGH_RISK / 验收摘要\nActivityKit Live Activity Token"]
        ExtHook["外部触发器\nGitHub CI / Sentry / Webhook"]
        Server --> APNs
        ExtHook -->|"HMAC Webhook"| Server
    end

    subgraph Remotes["三层零强制安装远端节点 (与 This Mac 平权, 统一抽象为 Node)"]
        subgraph Tier3Node["Tier 3 · 跨网/NAT 单文件静态 Go (零 Node/Python/Docker)"]
            NetdR["airtty-netd (systemd / LaunchAgent / Service)\nCGNAT 打洞 + 0ms 热迁移 + 12h PEER_PTY\nGPU 遥测 + Mac 合盖离线 Autopilot 续跑"]
            HookR["Remote AgentAdapter 单元\nAirTTY Agent Protocol v1"]
            AgentsR["Remote Shells & Agents in Worktrees"]
            NetdR <--> HookR
            AgentsR --> HookR
            NetdR <--> AgentsR
        end
        subgraph Tier2Node["Tier 2 · 局域网双端已装 AirTTY (零服务端)"]
            LANPeer["SMLD 组播自动发现 (lan_discovery.go)\n免 IP / 免 sshd / 免公网服务器"]
        end
        subgraph Tier1Node["Tier 1 · 局域网/公网/跳板 远程零安装"]
            SSHD["标准 sshd + tmux/zellij\n(16跳跳板 / BDP SFTP / 零Agent遥测)\nMac在线时 SSH -R 反向隧道回传审批"]
        end
    end

    Mac <-->|"AF_UNIX Control IPC"| NetdL
    Mac -.->|"Tier 1 直连 SSH / -R 审批隧道"| SSHD
    MacMAS <-->|"SMMobile In-Process"| Server
    iOS <-->|"Ed25519 mTLS QUIC\n(Tier 2 SMLD LAN / Tier 3 CGNAT P2P)"| NetdL
    iOS <-->|"Ed25519 mTLS QUIC P2P"| NetdR
    NetdL <-->|"Tier 2 SMLD LAN <50ms QUIC"| LANPeer
    NetdL <-->|"Tier 3 Ed25519 mTLS QUIC P2P\n(--on node 跨机 Autopilot/DAG)"| NetdR
    iOS -.->|"单跳 SSH / SFTP"| SSHD
    NetdL <-->|"Signal WS / 兜底中继"| Relay
    NetdR <-->|"Signal WS / 兜底中继"| Relay
    iOS <-->|"Signal WS / 兜底中继"| Relay
    Relay <--> Server
    NetdL <-->|"脱敏 AgentEvent / 签名审批"| Server
    NetdR <-->|"脱敏 AgentEvent / 签名审批"| Server
    APNs -->|"高危锁屏审批 / 验收摘要 / 灵动岛"| iOS
    Web <-->|"REST API"| Server
    Win <-->|"Signal WS / 兜底中继 (经本地 airtty-netd.exe)"| Relay
```

#### 4.1.1 三层远程连接架构与数据面边界（N9 锁定）

| 层级 | 发现与传输路径 | 远端部署 | 控制面 / 审批通道 | 数据面（终端 / SFTP） | Mac 合盖/离线行为 |
| :---: | --- | --- | --- | --- | --- |
| **Tier 1 · SSH 零安装** | 直连 IP / DNS / 16 跳跳板（`sshcore`） | **零安装**（仅 OS 内置 `sshd`） | Mac 在线时经 **SSH `-R` 反向转发**将远端 Agent Hook 审批隧道回本机 `airtty-netd`（无 `sshd` 转发权限时退回屏幕探针） | 标准 SSH + BDP SFTP（`PoolLaneBulk`） | `tmux` 进程继续跑，但**无离线 APNs 审批推送、无 0ms 热迁移、无 Mac 合盖后 Autopilot 自动推进** |
| **Tier 2 · 局域网 `SMLD`** | 同网段 IPv4 `239.255.77.83:41829` / IPv6 `[ff02::7373:686d]:41829` 组播信标（[lan_discovery.go](../mesh/netd/lan_discovery.go#L20-L39)） | 桌面内置（零 IP / 零 `sshd` / **零公网服务器**） | 本地 Ed25519 TOFU 验签 + 直连 QUIC IPC | Ed25519 mTLS QUIC 直连（`<50ms` 发现，RTT `<5ms`） | 仅局域网直连，无公网服务器依赖；需跨网或 APNs 时无缝升至 Tier 3 |
| **Tier 3 · 跨网 `airtty-netd`** | 双端口 STUN + Birthday-Paradox CGNAT 打洞 + 对称 NAT 兜底 `SMUR` 中继 | 桌面内置；无头 Linux/NAS/GPU 机装 **1 个静态 Go 单文件**（**零 Node/Python/Docker 依赖**） | 远端 `airtty-netd` 独立直连 `airtty-server` 上报脱敏 `AgentEvent` 并触发 APNs | 默认 **P2P QUIC 直连**；0ms `ResumableStream` 中继→P2P 热升级；12h 零 `sshd` `PEER_PTY` | **完整离线续航**：Mac 合盖后远端 `Autopilot` 与 Agent 照常推进，分级自动审批照常执行，高危动作与验收摘要直推 iPhone |

- **`airtty-server` 极轻定位**：单文件 Go 二进制 + SQLite（个人自托管）/ MySQL（官方托管与 Team）；只承载鉴权、信令、双端口 STUN、APNs 推送、轻量事件收件箱与对称 NAT 兜底 E2EE 中继（**终端与 SFTP 流量默认不经过服务端**），常规 **1 vCPU / 1 GB RAM** 云主机即可稳定运行。

#### 4.1.2 严格两层协议隔离边界（N7 锁定）

```mermaid
flowchart TB
    subgraph Upper["上层核心与多端 (只认自研协议, 严禁出现厂商 CLI 字段)"]
        direction LR
        UI["macOS / iOS / iPad / Windows UI"]
        AP["AirTTY Autopilot 编排引擎"]
        POL["分级自动审批策略引擎"]
        PUSH["APNs / Live Activity / 持久化"]
    end

    Contract["AirTTY Agent Protocol v1 (mesh/proto)\nAgentEvent: session.started | turn.working | approval.requested | approval.resolved | turn.completed | turn.failed\nApprovalEnvelope: 统一风险等级 + 脱敏预览 + Ed25519 签名决策 + 审计来源"]

    subgraph Lower["下层隔离适配单元 (mesh/netd/adapters/{cli}/ · 零第三方包装 SDK / 禁止非官方 npm 插件)"]
        direction LR
        A1["claude/\nManifest + Go stdlib\n+ Golden Fixtures"]
        A2["codex/\nManifest + Go stdlib\n+ Golden Fixtures"]
        A3["gemini/\nManifest + Go stdlib\n+ Golden Fixtures"]
        A4["agy/\nManifest + Go stdlib\n+ Golden Fixtures"]
        A5["opencode/\nManifest + Go stdlib\n+ Golden Fixtures"]
        FB["三级自动降级链\nL1 官方阻塞API -> L2 官方只读事件 -> L3 屏幕探针"]
    end

    Upper <-->|"仅消费规范 Schema"| Contract
    Contract <-->|"双向翻译, 故障隔离在单文件"| Lower
```

### 4.2 统一领域模型（零 AI/终端割裂的 ER 图与核心字段）

**核心设计原则（对齐 D4）**：不再拆分“普通终端对象”与“AI 任务对象”。一个 `SESSION` **永远对应一个原生 PTY 终端**（可独立挂在某节点下作为 ad-hoc 终端，也可归属于绑定 `WORKTREE` 的 `WORKSPACE`）；当终端内运行了 Agent CLI 时，动态写入 `agent_kind`、`integration_tier` 与 `turn_state` 即可激活审批、状态胶囊与 Diff 增强，普通 Shell 保持 `agent_kind = none`、`turn_state = none`。

```mermaid
erDiagram
    ACCOUNT ||--o{ DEVICE : "owns"
    ACCOUNT ||--o{ NODE : "registers"
    ACCOUNT ||--o{ BOT : "configures"
    DEVICE ||--o| NODE : "hosts_when_daemon_enabled"
    NODE ||--o{ PROJECT : "stores_repo"
    NODE ||--o{ SESSION : "hosts_adhoc_or_ws_pty"
    PROJECT ||--o{ WORKTREE : "isolates"
    PROJECT ||--o{ WORKSPACE : "contains"
    WORKTREE ||--o| WORKSPACE : "backs"
    WORKTREE ||--o{ WORKTREE : "parent_worktree"
    WORKSPACE ||--o{ SESSION : "groups"
    WORKSPACE ||--o{ EVENT : "emits"
    SESSION ||--o{ APPROVAL_REQUEST : "originates"
    WORKSPACE ||--o{ APPROVAL_REQUEST : "blocks_on"
    RUN ||--|{ DISPATCH : "schedules"
    WORKSPACE ||--o{ DISPATCH : "attempted_by"
    RUN ||--o{ DECISION_GATE : "pauses_at"
    BOT ||--o{ AUTOMATION : "triggered_by"
    AUTOMATION ||--o{ WORKSPACE : "spawns"

    ACCOUNT {
        string id PK
        string email
        int token_version
        string tier "free|pro|team"
    }
    DEVICE {
        string id PK
        string account_id FK
        string node_pubkey "Ed25519"
        string machine_id "SHA-256 deterministic"
        string platform "macos|ios|ipados|windows|linux"
        int protocol_version
    }
    NODE {
        string id PK
        string kind "local|ssh|mesh|jump"
        string connect_tier "local|tier1_ssh_bare|tier2_lan_smld|tier3_mesh_netd"
        string display_name
        bool is_default_local "true for This Mac"
        string capabilities "netd|ssh_rev_hook|smld|tmux|sftp|gpu|triage"
        json self_policy_signed
        int max_concurrent_agents
        datetime last_seen_at
    }
    PROJECT {
        string id PK
        string node_id FK
        string root_path
        string default_branch
        string default_agent
        string config_source "native_yaml|none"
    }
    WORKTREE {
        string id PK
        string project_id FK
        string parent_worktree_id FK
        string path
        string branch
        string base_commit
        string state "active|sleeping|dirty_blocked|archived"
    }
    WORKSPACE {
        string id PK
        string project_id FK
        string worktree_id FK
        string node_id FK
        string title
        string source "manual|automation|alert_triage"
        string lifecycle_state "active|paused_sleep|in_review|completed|archived|failed"
        string permission_mode "approve_first|allow_edits|yolo_session"
    }
    SESSION {
        string id PK
        string node_id FK
        string workspace_id FK "nullable for plain node shell"
        string title
        string cwd
        string agent_kind "none|claude|codex|gemini|agy|opencode|aider|custom"
        string turn_state "none|idle|thinking|tool_running|waiting_approval|waiting_input|turn_done|error"
        string connection_state "attached|detached_alive|reconnecting|host_offline|exited"
        string pty_session_id "mpty-..."
        string tmux_locator
        string integration_tier "raw|l1_blocking_api|l2_readonly_event|l3_screen_probe"
        int ring_capacity_bytes
        int exit_code
    }
    RUN {
        string id PK
        string title
        string goal_prompt
        string coordinator_workspace_id FK
        string strategy "autopilot|dag|fanout_race|broadcast"
        string status "planning|running|waiting_gate|completed|cancelled|failed"
        string acceptance_summary_md
        bool auto_start
    }
    DISPATCH {
        string id PK
        string run_id FK
        string workspace_id FK
        string target_node_id FK
        string depends_on_json
        string upstream_handoff_ref "summary+diff+test_output"
        int attempt
        int max_retries "default 2-3"
        string status "pending|ready|dispatched|retrying|completed|failed|blocked"
    }
    DECISION_GATE {
        string id PK
        string run_id FK
        string prompt_summary
        string status "open|resolved|rejected|expired"
        string resolved_by_device_id
    }
    EVENT {
        string id PK
        int64 seq
        string workspace_id FK
        string session_id FK
        string protocol_event "session.started|turn.working|approval.requested|approval.resolved|turn.completed|turn.failed"
        string source "adapter_l1|adapter_l2|probe_l3|policy|autopilot|server"
        string summary_redacted
        datetime occurred_at
    }
    APPROVAL_REQUEST {
        string id PK
        string workspace_id FK
        string session_id FK
        string tool_name
        string command_preview_redacted
        string risk_level "low|medium|high|critical"
        string status "pending|auto_approved|approved|denied|expired|superseded"
        string decision_source "auto_policy|user_mac|user_mobile|timeout_deny"
        string policy_rule_id
        string decision_signature "Ed25519"
        datetime expires_at
    }
    BOT {
        string id PK
        string name
        string node_id FK
        string agent_kind
        string soul_md_path
        string memory_md_path
        string tool_policy "readonly_triage|scoped_repo"
    }
    AUTOMATION {
        string id PK
        string bot_id FK
        string trigger_kind "manual|cron|webhook|metric_alert|ci_failure"
        string schedule_or_rule
        int cooldown_seconds
        bool enabled
    }
```

#### 三态正交解耦规则（绝不混为一个枚举）

- **`WorkspaceLifecycleState`（工作区业务生命周期）**：`active` ⇄ `paused_sleep` → `in_review` → `completed` / `failed` → `archived`。只有显式结果或用户验收才进入 `completed`/`archived`；临时 ad-hoc 终端（`workspace_id == nil`）无需生命周期负担，关闭即销毁。
- **`TurnState`（终端内可选 Agent 轮次态）**：`none`（普通 Shell / vim / docker logs 等非 Agent 进程）、`idle`、`thinking`、`tool_running`、`waiting_approval`、`waiting_input`、`turn_done`、`error`。同一 `SESSION` 可在普通 Shell 与多轮 Agent CLI 之间自由进出。
- **`ConnectionState`（底层链路与 PTY 进程态）**：`attached`、`detached_alive`、`reconnecting`、`host_offline`、`exited(code)`。当 Mac 合盖或服务器断网时，**保留最后一次 `TurnState` 与时间戳**，仅将 `ConnectionState` 置为 `host_offline`，严禁伪造 `idle` 或 `completed`；`TurnState` 与 `ApprovalRequest` 收到乱序/重复 `eventId` 时按 `(session_id, seq)` 幂等去重。

```mermaid
stateDiagram-v2
    [*] --> none
    none --> idle : agent_cli_detected
    idle --> none : agent_cli_exited
    turn_done --> none : agent_cli_exited
    error --> none : agent_cli_exited
    idle --> thinking : prompt_sent / adapter.user_prompt
    thinking --> tool_running : adapter.tool_allowed
    thinking --> waiting_approval : adapter.approval_ask
    tool_running --> waiting_approval : adapter.approval_ask
    waiting_approval --> tool_running : approval.resolved (auto_policy | signed allow)
    waiting_approval --> thinking : approval.resolved (deny | timeout_deny)
    tool_running --> thinking : adapter.post_tool
    thinking --> waiting_input : adapter.notification / probe.prompt
    thinking --> turn_done : adapter.stop / exit=0
    tool_running --> error : adapter.error / nonzero_fatal
    waiting_input --> thinking : user_reply
    turn_done --> thinking : next_turn_prompt
    error --> thinking : retry_turn
```

### 4.3 本地持久化与跨端同步边界

直接避开 Electron 类工具主进程同步 SQLite 锁死 UI（如 `#56513`）和旧版存储割裂问题；因零老用户迁移包袱（D4），`WorkspaceStore.sqlite` **全新落盘、无需编写 `servers.v1` 旧格式迁移脚本**（亦移除 [MacInProcessCoreBridge.swift](../App/macOS/App/MacInProcessCoreBridge.swift#L18-L39) 中的旧 `SSHMon/mesh` 迁移代码）：

| 存储位置 | 承载内容 | 并发与容量策略 | 同步 / 隐私边界 |
| --- | --- | --- | --- |
| **新建 `WorkspaceStore.sqlite`**（置于 `SSHMonPersistence`） | `NodeRecord`（含默认 `This Mac`）、`Project`、`Worktree`、`Workspace`、`Session`（含持久化 **`ptySessionID`**）、`DiffComment`、`Snippet/Runbook`、`ApprovalLog`、`TrustedConfigHash` | Swift `actor` 单写者 + **严格异步后台队列**（禁止任何 `@MainActor` 同步 SQLite 调用）；`WAL`、`synchronous=NORMAL`、`PRAGMA user_version` 防降级；与 [HistoryStore.swift](../Packages/SSHMonKit/Sources/SSHMonPersistence/HistoryStore.swift#L7-L101) 完全分离，**不侵占其 `256 MiB`（`max_page_count=65536`）时序预算** | 完整元数据与行批注仅存本机/宿主；新配置直入 SQLite，不再堆入 `UserDefaults`（[AppModel.swift](../App/macOS/App/AppModel.swift#L12-L63)） |
| **宿主 `airtty-netd` 状态目录** | `identity.json`、`revocations.json`（**新增持久化撤销表**）、`pty_sessions_meta.json`、可选滚动 transcript 日志（`~/.airtty/transcripts/<sid>.log`，单文件上限 32 MiB） | 原子 temp+rename 写入，`0700` 目录 / `0600` 文件权限 | **源码、完整提示词、原始 PTY 字节流、SSH 私钥、模型凭证永不上传 `airtty-server`** |
| **App Group `AtomicSnapshotStore`**（[AtomicSnapshotStore.swift](../Packages/SSHMonKit/Sources/SSHMonPersistence/AtomicSnapshotStore.swift#L17-L75)） | 新增 `SessionSnapshots/` 脱敏 JSON（每文件 ≤ 256 KiB，拒绝 symlink）：活跃会话数、待审批数、脱敏标题 | `SSHMonShared` 零外部依赖读取，供 macOS/iOS WidgetKit 与 Live Activity 展示 | 零凭据、零命令正文、锁屏仅通用提示 |
| **Snippet / Runbook 跨端同步** | 统一复用 [TerminalSnippetStore.swift](../Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSnippetStore.swift#L17-L159)，**删除**重复的 [MobileSnippetVault.swift](../App/iOS/Terminal/MobileSnippetVault.swift#L7-L127) | 直存 `WorkspaceStore.sqlite`，带 `updatedAt` + `version`（LWW 合并） | 经 `mesh/server` 端到端加密 blob 或同账号 Mesh 同步（修复 [TerminalCommandPaletteController+Items.swift](../App/macOS/Terminal/CommandPalette/TerminalCommandPaletteController+Items.swift#L136) 名不副实文案） |
| **iOS `ptySessionID` 持久化** | 修复 [MobileTerminalSessionController.swift](../App/iOS/MobileTerminalSessionController.swift#L50-L55) 仅内存保存的问题 | 建连即写入 `WorkspaceStore.sqlite`（含 `nodeID`、`workspaceID`、`receivedBytes`、`detachedAt`），12h 过期自动清理 | 冷启动后自动续接活跃 PTY |
| **`mesh/server` 数据库** | 现有 12 张表 + 新增 `workspaces`、`session_events`、`approvals`、`node_inbox_commands`、`notification_outbox`、`webhook_endpoints`、`inbound_triggers` | **解决 `MaxOpenConns(1)` 瓶颈**（[models.go](../mesh/server/models.go#L570)）：个人自托管 SQLite 拆分为 **1 写连接池 + N 读连接池**（仅非 `:memory:` WAL 文件模式）；官方托管与 Team 版强制使用 MySQL 驱动（[models.go](../mesh/server/models.go#L581-L603)，`MaxOpenConns(50)`） | 仅存脱敏摘要、状态、游标、截断预览与可选 E2EE 扩展负载 |

---

## 5. 关键底座与协议改造清单（源码级精确映射）

### 5.1 托管 PTY 升级（`mesh/netd/pty_sessions.go`）

`pty_sessions.go` 仅 762 行、锁粒度清晰，是改造收益最高的单点模块（预估 **3–5 天 Go 核心 + 1–2 天协议联调**）：

| 改造项 | 现状与源码位置 | 目标设计 |
| --- | --- | --- |
| **1. 同账号多设备归属** | `managedPTYSession.ownerPub` 绑定单一设备 Ed25519 公钥，[pty_sessions.go](../mesh/netd/pty_sessions.go#L119-L131) 恒定时间比对直接拒接同账号另一设备（测试见 [pty_sessions_test.go](../mesh/netd/pty_sessions_test.go#L265)） | 复用 [streams.go](../mesh/netd/streams.go#L374-L394) 的 `authorizeInboundStream`：保存 `ownerUserID` + `shareScope`。同账号下所有已审批且无公钥冲突的设备均可 attach；跨账号 `GrantTicket` 仍绑定 `grantID` + `granteeUserID` |
| **2. 多端并发 Multi-Attach** | 单指针 `active *ptyAttachment`（[pty_sessions.go](../mesh/netd/pty_sessions.go#L78)），新连接直接 `cancel()`/`Close()` 踢掉旧流（[pty_sessions.go](../mesh/netd/pty_sessions.go#L566-L573)） | 升级为 `attachments map[uint64]*ptyAttachment`（含独立 `cursor`、`nodeID`、`clientInstanceID`、`deviceName`、`role`、`cols`、`rows`）。仅当同一 `(nodeID, clientInstanceID)` 热迁移重连时替换旧腿；[pty_sessions.go](../mesh/netd/pty_sessions.go#L695-L718) 的 `detach()` 仅在 `len(attachments) == 0` 时启动 12h `detachTimer` |
| **3. 写权与主控仲裁** | 无概念 | 引入 `controllerID uint64` 与 `writeMode`（默认 `exclusive`，可选 `shared`）；新增帧类型 **`PTYFrameControl = 8`**（JSON 载荷：`claim_control`、`release_control`、`presence_update`、`control_denied`）。`observer` 的 `PTYFrameData` 默认丢弃并回发 `control_denied`（含当前主控设备名）；手机点「接管输入」发送 `claim_control` 显式抢占，桌面立即显示琥珀色“iPhone 正在控制输入”横幅 |
| **4. Resize 仲裁** | 任意新连接可改写 PTY 尺寸 | **禁止 `observer` 触发 `s.pty.Resize`**，默认以 `controller` 尺寸为准（可选 `min` 协同策略）；避免 iPhone（56×28）只读查看时把 Mac（180×50）上的 Claude Code TUI 压变形 |
| **5. 慢观察者背压解耦** | [pty_sessions.go](../mesh/netd/pty_sessions.go#L409-L440) 对唯一 `active` 阻塞 `readPTYLoop` | **仅对 `controller`（或最近 10s 活跃主腿）施加背压**；弱网/后台 `observer` 允许被环形缓冲甩开，下次追赶发现 `cursor < rawBase` 时发送 `PTYOverflowRecoverySequence`（[pty_sessions.go](../mesh/netd/pty_sessions.go#L38)）+ 对齐后的新 `BaseOffset`，绝不拖死 Mac 与子进程 |
| **6. Ring Buffer 扩容** | `defaultPTYRingCapacity = 256 KiB`（[pty_sessions.go](../mesh/netd/pty_sessions.go#L29)），多 Agent 高吞吐几秒写满 | 支持按会话配置 `1 MiB – 4 MiB`（普通 shell 维持 256 KiB，Agent 会话默认 **2 MiB**，检测到 Agent 时也可动态扩容）；`maxManagedPTYSessions = 64`（[pty_sessions.go](../mesh/netd/pty_sessions.go#L32)）保留并增加全局内存上限保护（如 ≤ 128 MiB） |
| **7. 自定义 `cwd/argv/env` 与枚举** | [pty_unix.go](../mesh/netd/pty_unix.go#L25-L44) / [pty_windows.go](../mesh/netd/pty_windows.go#L42) 仅启 `$HOME` 登录 Shell；无 `ListSessions` | 扩展 `StreamOpenRequest`（[models.go](../mesh/proto/models.go#L656-L668)）增加 `Cwd`、`Command`、`Args`、`Env`（仅白名单追加，保留 UTF-8 locale 清理）、`AttachMode`（`create|attach|observe|takeover`）、`ClientInstanceID`、`Labels`（`projectId`/`workspaceId`/`agentKind`）；新增 `StreamKind = PEER_PTY_CTRL` 提供 `ListSessions` / `InspectSession` / `CreateSession` / `TerminateSession` |
| **8. `Detach` vs `Close` 语义分离** | 收到 `PTYFrameClose`（type=4）直接 `TerminateSession`（[pty_sessions.go](../mesh/netd/pty_sessions.go#L635-L637)）；目前 iOS 靠断开连接模拟 detach（[terminal.go](../mesh/mobile/terminal.go#L259)） | 新增 **`PTYFrameDetach = 9`**（显式摘除本端 attachment 且不杀进程）；`PTYFrameClose` 仅允许 `controller` 或同账号 `owner` 发送且需显式确认 |

### 5.2 本机守护进程保活架构与分发边界（D2 锁定方案 A）

彻底消除 `SSHMON-MASTER-PLAN.md` 中“进程内内核又能跨 App 崩溃存活”的物理自相矛盾：

1. **macOS Direct（`SSHMON_MAS_BUILD=NO`，已锁定为唯一完整工作台）**：
   - [MeshDaemonController+DaemonProcess.swift](../App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift#L28-L52) **已具备**“先探测既有 `control.sock`，版本与路径一致则复用”的能力。
   - **改造动作**：
     - 去掉启动参数 `--watch-ppid \(getpid())`（[MeshDaemonController+DaemonProcess.swift](../App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift#L75-L80)、[main.go](../mesh/netd/cmd/sshmon-netd/main.go#L133)）。
     - 通过 `SMAppService.agent(plistName: "com.airtty.netd.plist")` 注册用户态 LaunchAgent（当前 [RuntimeOptions.swift](../App/macOS/App/RuntimeOptions.swift#L214) 仅注册 `mainApp`），未授权时回退 `setsid` 脱离父进程组启动。
     - `AppModel.shutdown()`（[AppModel.swift](../App/macOS/App/AppModel.swift#L373-L399)）与 [MeshDaemonController+DaemonProcess.swift](../App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift#L263-L285) 改为**默认仅 `detach` UI 附着、不杀 `airtty-netd`**；菜单新增「退出并停止后台会话（`⌥⌘Q`）」。
     - [WorkspaceWindowController.swift](../App/macOS/Fleet/Windows/WorkspaceWindowController.swift#L290) 关窗时不再调用 [WorkspaceWindowController+Actions.swift](../App/macOS/Fleet/Windows/WorkspaceWindowController+Actions.swift#L301) 的 `tab.stop()` 杀会话，托管终端与 Agent 全部保持后台运行。
     - 二进制热升级（[MeshDaemonController+DaemonProcess.swift](../App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift#L208)）前先查 `activePTYCount`；若 `> 0` 则提示用户「立即重启并中断 N 个活跃会话 / 等待空闲后重启」。
     - **Unix socket 路径与 `sun_path` 104 字节上限精确核算**：从共享 `/tmp/sm-mesh-<uid>/control.sock` 迁至 `~/Library/Application Support/AirTTY/run/c.sock`（`0700`）。macOS `sockaddr_un.sun_path` 上限为 **104 字节**（**103** 可用 UTF-8 字节 + `1` 字节 NUL）：固定段 `/Users/`（`7B`）+ `/Library/Application Support/`（`29B`）+ `AirTTY`（**`6B`**）+ `/run/c.sock`（`11B`）= **`53` 字节**（含 NUL 共 `54B`），为 `<username>` 预留 **`50` 字节**安全余量（`103 - 53 = 50`；`53 + 50 + 1 = 104`）。若实测 UTF-8 路径 `≥ 100` 字节，自动降级至 `~/Library/Caches/AirTTY/c.sock`（固定段 `7 + 16 + 6 + 7 = 36B`，用户名余量 **`67B`**）或短临时目录。
     - **合盖与休眠边界**：MacBook 使用电池合盖后 macOS 会挂起本地进程（LaunchAgent 无法对抗深度睡眠）。有活跃 Agent 时可选开启 `IOPMAssertion` 防止**空闲休眠**（并在菜单栏明示）；需要离席合盖继续跑的长任务，引导使用 M4 一键 `handoff --on <node>` 交接到常在线远端主机。
2. **Linux 无头主机**：单文件 `airtty-netd daemon` 配合一键安装脚本注册 `systemd --user`（支持 `loginctl enable-linger` 登出保活）。
3. **Windows（`windows/`）**：[MeshDaemonController.cs](../windows/src/SSHMon.Core/Mesh/MeshDaemonController.cs#L232-L233) 同步在 M5 去除 `--watch-ppid`，升级为后台会话 / 可选 Windows Service 托管 ConPTY。

#### 分发轨道能力矩阵（D2 锁定方案 A，绝不为 MAS 妥协 daemon）

| 能力 | macOS Direct（官网直发，**唯一完整工作台**） | macOS MAS（App Store **轻量远程伴侣端**） | iOS / iPadOS App Store |
| --- | --- | --- | --- |
| 编译开关与签名 | `SSHMON_MAS_BUILD=NO` / Hardened Runtime + 公证 | `SSHMON_MAS_BUILD=YES` / App Sandbox | `SSHMonIOS` / `aps-environment` + `time-sensitive` |
| 外部 Helper `airtty-netd` | **支持**（`Contents/Helpers/`，LaunchAgent 独立保活） | **禁止**（`Config/` [README.md](../Config/README.md#L18)） | **禁止**（进程内 `SMMobile_Init`） |
| 托管本机终端 / Agent PTY（跨重启） | **完整支持** | **不支持**（定位纯远程伴侣；仅可出站 SSH/Mesh） | 不支持（随身遥控端） |
| 入站 `PEER_PTY` / `PEER_SFTP` | **支持** | **硬禁用**（`SandboxInProcess: true`，[streams.go](../mesh/netd/streams.go#L462-L465)） | **硬禁用**（[daemon.go](../mesh/netd/daemon.go#L334-L345)） |
| 出站 SSH / 多跳 / SFTP / Mesh | **完整（16 跳 + `~/.ssh` + 外部 IDE 直达）** | 进程内 `sshcore` + 安全书签（无 `~/.ssh` 直读） | 进程内 `sshcore`（策略层限单跳，见 [HANDOFF.md](../HANDOFF.md#L30)） |
| 通知推送机制 | 现 [macOS.entitlements](../Config/macOS.entitlements#L1-L5) 为空 `<dict/>`；MVP 走在线 WS/IPC + 本地 `UNUserNotificationCenter`，无需强制申请 macOS APNs 简化公证 | 同左（在线 WS 驱动本地通知） | **已配置 APNs**，M2 补可操作 `category` 与 Live Activity Push |

#### 5.2.1 三层零强制安装远程连接与 `airtty-server` 轻量化实现（N9 源码映射）

| 连接层级 | 核心复用 / 改造模块 | 远端安装与依赖 | 能力与硬边界 |
| :---: | --- | --- | --- |
| **Tier 1 · 零安装 SSH 直连**（局域网 / 公网 IP / 跳板机） | 复用 `mesh/sshcore`（最多 16 跳跳板）、BDP SFTP、`tmux` 会话恢复与零 Agent Linux `/proc` 遥测；**M2 新增 SSH `-R` 反向隧道审批桥**（`tcpip-forward` / `streamlocal-forward@openssh.com` 将远端临时 loopback 端口映射回本机 `airtty-netd` 本地审批端点 + `AIRTTY_HOOK_TOKEN`） | **远程零安装**（仅需 OS 内置 `sshd`；无需 `airtty-netd`） | 完整终端、SFTP、端口转发、Linux 指标、`tmux` 托管 Agent；**Mac 在线时支持远端 Hook 阻塞审批**（若远端 `sshd` 禁用 `AllowTcpForwarding` 则自动降级至 L3 屏幕探针）。**边界**：无 NAT 穿透、无 0ms `PEER_PTY` 热迁移、Mac 休眠/合盖时无离线 APNs 与离线 Autopilot |
| **Tier 2 · 局域网零服务端 `SMLD`**（双端已装 AirTTY） | 直接复用 [lan_discovery.go](../mesh/netd/lan_discovery.go#L20-L39)（`SMLD` v1 组播信标：IPv4 `239.255.77.83:41829` / IPv6 `[ff02::7373:686d]:41829`，M0 将 Bonjour 服务名切为 `_airtty-mesh._udp`） | 桌面内置，**零 IP / 零 `sshd` / 零公网服务器** | Ed25519 TOFU 验签后 `<50ms` 发起直接 mTLS QUIC 建连（终端、SFTP、审批、指标全本地高速直通）；仅限同 L2/Wi-Fi 网段 |
| **Tier 3 · 跨网/NAT 单文件 `airtty-netd`**（家庭 NAT / 公司内网 / CGNAT） | 复用 `mesh/netd`（`magicsock.go` 双端口 STUN + Birthday-Paradox 打洞 + `ResumableStream` 热升级 + `pty_sessions.go` 12h `PEER_PTY` + `metrics.go` GPU/VRAM 采集） | 桌面随 GUI 内置；无头 Linux/NAS/GPU 机仅装 **1 个静态 Go 单文件**（`CGO_ENABLED=0`，**零 Node / Python / Docker 运行时依赖**） | 解锁 CGNAT P2P 打洞、0ms 中继→P2P 热升级、零 `sshd` 12h `PEER_PTY`、GPU/VRAM 遥测、**Mac 合盖后离线 Autopilot 续跑**、直连 `airtty-server` 推 APNs |
| **配套 `airtty-server`（极轻控制面）** | `mesh/server` 单文件 Go + SQLite（个人自托管 1 写 + N 读连接池）或 MySQL（托管/Team） | 单二进制 / 单 Docker 镜像，**1 vCPU / 1 GB RAM** 即可运行 | **仅处理**鉴权、信令 WS、双端口 STUN（`:3478/:3479`）、APNs 推送、轻量事件收件箱与仅在对称 NAT 阻断 P2P 时触发的兜底 E2EE `SMUR` 中继；终端/SFTP 流量默认 P2P 直连 |

#### 5.2.2 零系统网络侵入与代理共存硬约束（N10 源码映射）

- **OS 网络栈零变更不变量**：全栈禁止创建系统级 TUN / 虚拟网卡（`utun` / `wintun` / `tun0`），禁止写入 OS 路由表、DNS、系统代理或防火墙规则。既有 [tun_bypass.go](../mesh/netd/tun_bypass.go) 与 [tun_bypass_windows.go](../mesh/netd/tun_bypass_windows.go) 严格限定为**只读**物理接口探测 + `airtty-netd` 自身 P2P UDP/控制面 socket 的 per-socket 绑定（macOS `IP_BOUND_IF` / Windows `IP_UNICAST_IF`），确保与 Clash / sing-box / 企业 VPN 和平共存。
- **AI 模型流量原生直出**：`airtty-netd` **绝不**作为全局代理或 VPN 网关，严格仅承载加密应用到应用链路（PTY、SFTP、Hook 审批/事件、遥测快照、显式单端口转发）。宿主上的 5 大 Agent CLI 100% 沿用宿主原生网络栈与 `HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` / 系统代理 / Clash / sing-box / 企业 VPN，AirTTY 绝不修改或劫持其网络环境变量。
- **`airtty hook-bridge` 独立直连回环**：仅 `airtty hook-bridge` 进程内部访问 `127.0.0.1` 审批端点的 `http.Transport` 显式置 `Proxy: nil`（禁用 `http.ProxyFromEnvironment`），防止本地审批回环请求被用户代理工具劫持，同时保持 Agent CLI 子进程环境完全洁净。

### 5.3 `AirTTY Agent Protocol v1` 自研主干协议、声明式薄 `AgentAdapter` 与 5-CLI 阻塞审批（N6 + N7 锁定）

依据 **N6（全量 5-CLI Tier-1）** 与 **N7（自研主干协议 + 声明式薄 `AgentAdapter` + 零第三方依赖）**，AirTTY 确立**严格两层隔离规则**：

1. **上层（消费层）只认自研规范协议 `AirTTY Agent Protocol v1`（`mesh/proto`）**：
   - macOS / iOS / iPadOS / Windows UI、`AirTTY Autopilot` 编排引擎、分级自动审批策略引擎、APNs 推送与持久化层 **只消费** `mesh/proto/agent_protocol.go` 中定义的 **`AgentEvent`** 与 **`ApprovalEnvelope`** 两大规范结构。
   - **规范事件枚举严格收口为 6 项**：`session.started`、`turn.working`、`approval.requested`、`approval.resolved`、`turn.completed`、`turn.failed`。
   - **硬红线：绝不向核心引擎、服务端或客户端 UI 泄漏任何厂商 CLI 专有字段**（如 Claude 的 `updatedInput`、`agy` 的 camelCase `protojson`、OpenCode 的 `permission.asked` / `requestID`、Gemini 的 `60000ms` 毫秒字段或 Codex 的 `hooks.json` 格式）。
2. **下层（隔离适配层）每个 CLI 强制包含“三件套”（`mesh/netd/adapters/<cli>/`）**：
   - **(a) 声明式能力 Manifest（`manifest.yaml`，编译期 `go:embed`）**：声明 `binaryName`、`minVersion`、`probeCmd`（版本与特性探测）、`transportMode`（`http_hook | command_shim | http_sse | acp_stdio | app_server_rpc`）、`timeoutUnit`（`s | ms`）与 `timeoutCeiling`、`isolationMethod`、`defaultRiskRules`（默认工具风险映射）。
   - **(b) 纯 Go 标准库薄转换器（`AgentAdapter`）**：仅使用 Go stdlib（`net/http`、`encoding/json`、`os/exec`、`bufio`）直连**官方厂商原生接口**（官方 Hook、`opencode` 官方内嵌 HTTP/SSE Server、`codex` 官方 `app-server` 等）。**严禁引入任何第三方包装 SDK、社区桥接库或非官方 npm 插件（明确禁止 `@opencode-ai/plugin` 等外部插件依赖）**。
   - **(c) Golden Fixtures 契约测试套件（`testdata/*.json`）**：固化每个 CLI 官方 stdin/stdout/HTTP/SSE/JSON-RPC 样本与异常边界（超时、空输出、非 JSON 杂音、高危命令）；上游 CLI schema 变更时第一时间在 CI 捕获，且**只需修改单个隔离适配器文件即可修复，零改动上层核心与多端 UI**。
3. **关于 ACP（`gemini --acp`、`agy acp`、`opencode acp`）的明确定义**：
   - ACP（Agent Client Protocol）是上述**官方厂商二进制原生内置的开放 stdio JSON-RPC 接口**（**不是**第三方云服务、外部中继或社区 SDK）；
   - 在 AirTTY 架构中，ACP **仅作为 `AirTTY Agent Protocol v1` 背后的可选底层传输方式之一**（与 HTTP Hook、command shim、HTTP/SSE、`codex app-server` 并列），**绝不作为 AirTTY 的核心协议耦合层**。

```go
// mesh/proto/agent_protocol.go — AirTTY Agent Protocol v1 规范契约（M1a）
type AgentEventType string

const (
    EventSessionStarted    AgentEventType = "session.started"
    EventTurnWorking       AgentEventType = "turn.working"
    EventApprovalRequested AgentEventType = "approval.requested"
    EventApprovalResolved  AgentEventType = "approval.resolved"
    EventTurnCompleted     AgentEventType = "turn.completed"
    EventTurnFailed        AgentEventType = "turn.failed"
)

type AgentEvent struct {
    ProtocolVersion int               `json:"protocolVersion"` // = 1
    EventID         string            `json:"eventId"`
    Seq             int64             `json:"seq"`
    Type            AgentEventType    `json:"type"`
    SessionID       string            `json:"sessionId"`
    WorkspaceID     string            `json:"workspaceId,omitempty"`
    NodeID          string            `json:"nodeId"`
    AgentKind       AgentKind         `json:"agentKind"`       // claude|codex|gemini|agy|opencode|other
    FallbackLevel   FallbackLevel     `json:"fallbackLevel"`   // l1_blocking_api|l2_readonly_event|l3_screen_probe
    SummaryRedacted string            `json:"summaryRedacted"` // 已脱敏，不含源码/密钥
    Approval        *ApprovalEnvelope `json:"approval,omitempty"`
    OccurredAt      time.Time         `json:"occurredAt"`
}

type ApprovalEnvelope struct {
    ApprovalID       string         `json:"approvalId"`
    Nonce            string         `json:"nonce"`
    ToolCategory     string         `json:"toolCategory"`   // read|search|edit|shell|git|network|deploy
    ActionPreview    string         `json:"actionPreview"`  // 截断脱敏命令/路径预览
    RiskLevel        RiskLevel      `json:"riskLevel"`      // low|medium|high|critical
    Status           ApprovalStatus `json:"status"`         // pending|auto_approved|approved|denied|expired
    DecisionSource   string         `json:"decisionSource"` // auto_policy|user_mac|user_mobile|timeout_deny
    PolicyRuleID     string         `json:"policyRuleId,omitempty"`
    SignedDecision   []byte         `json:"signedDecision,omitempty"` // Ed25519
    ExpiresAt        time.Time      `json:"expiresAt"`                // 默认 5min
}

// mesh/netd/agent_adapter.go — 下层薄转换器接口（纯 Go stdlib，零第三方 SDK）
type AgentAdapter interface {
    Manifest() AdapterManifest // 声明式能力清单（binary/minVersion/probe/transport/timeout/isolation/risk）
    Probe(ctx context.Context) (ProbeResult, error)
    PrepareLaunch(ctx context.Context, spec LaunchSpec) (LaunchMutation, error)
    Events() <-chan proto.AgentEvent
    ResolveApproval(ctx context.Context, env proto.ApprovalEnvelope) error
    Cleanup(ctx context.Context, sessionID string) error // 退出时原子清理临时/exclude 文件
}
```

#### 三级自动降级链（上游 CLI 改版永不弄瘫终端，N7 锁定）

| 降级层级 | 名称 | 触发条件 / 适用对象 | 能力边界与用户体验 |
| :---: | --- | --- | --- |
| **Level 1** | **官方阻塞审批 API** *(首选)* | 5 大 Tier-1 CLI 版本探测通过且官方阻塞通道健康：① Claude Code 官方 HTTP Hook；② Codex / Gemini / `agy` 静态 `airtty hook-bridge`（纯 Go stdlib 经 `c.sock`）；③ OpenCode 官方内嵌 HTTP+SSE；④ 可选官方 `codex app-server` / `acp` 底层传输 | 完整双向阻塞审批 + 分级自动审批策略引擎 + 精确 6 类 `AgentEvent` + 5 min 超时主动 `deny` 防 fail-open + 离线 APNs；**零全局配置篡改** |
| **Level 2** | **官方只读事件通道** *(自动降级)* | 上游 CLI 升级导致阻塞审批 schema 异常/超时、或用户显式关闭写拦截、或 CLI 仅暴露只读事件（如 `Stop` / `Notification` / `notify` / `exec --json` / 只读 SSE） | 保留精确回合开始/完成/失败事件与推送提醒；**不阻断命令也不盲发 `y\r`**，在终端内低调显示“已降级至 L2 只读事件”提示，审批回落到本地交互式 TUI |
| **Level 3** | **内置终端屏幕探针** *(终极兜底)* | L1/L2 均不可用、Aider / Cursor CLI / 自定义 Agent、或禁用 SSH `-R` 转发的零安装裸 SSH 主机 | 复用下沉至 `SSHMonCore` 的共享 [TerminalActivityStateMachine.swift](../App/macOS/Terminal/Session/TerminalActivityStateMachine.swift#L15-L238)、[TerminalScreenActivityProbe.swift](../App/macOS/Terminal/Session/TerminalScreenActivityProbe.swift#L33-L67) 与 [TerminalScreenActivityProbe+Patterns.swift](../App/macOS/Terminal/Session/TerminalScreenActivityProbe+Patterns.swift#L128-L203)（**删除重复弱化版** [MobileAICLIActivityDetector.swift](../App/iOS/Lifecycle/MobileAICLIActivityDetector.swift#L5-L67)，修复 5 项缺陷：共享代码、预编译正则 `L67`、DEC 2026 防护、非对称滞回、清除 `.runningCommand` 死分支 `L7`）。**只读提醒，绝不弄瘫 PTY 终端** |

#### 权威 5-CLI 阻塞式审批协议对比矩阵（2026-12-06 核查实证｜零第三方依赖）

*核查说明：`claude`、`agy`、`opencode` 已通过本机二进制 `--help` 及本地离线权威文档实证（`agy` 官方镜像 `https://antigravity.google/docs/hooks.md` / `plugins.md`）；`codex`、`gemini` 本机暂未安装，协议细节交叉核自官方文档检索，所有未在本机二进制实跑的字段均已列入第 9.2 节 M1 冒烟测试项（详见 2026-12-06 规划阶段 5-CLI 与品牌核查记录）。*
*远程零安装补充（N9）：Tier 1 零安装 SSH 远端主机在 Mac 在线时，通过 SSH `-R` 反向隧道即可把下述官方 Hook 请求回传本机 `airtty-netd` 执行分级自动审批与阻塞裁决。*

| Agent CLI（本机状态 / 分批） | 首选官方阻塞审批接口与事件 | 默认超时与超时策略 | 最干净零污染配置隔离方式 | 可选官方底层传输（仅 `AgentAdapter` 内部） | 关键协议坑点与硬约束 |
| --- | --- | --- | --- | --- | --- |
| **Claude Code**<br>`claude` `2.1.337`<br>*(已装 · **M1a**)* | **`PermissionRequest`**（`type: "http"` 首选 / `command` 兜底，含 `allowedEnvVars: ["AIRTTY_HOOK_TOKEN"]`）+ **`PreToolUse`**（`exit 2` 阻断）；辅以 `PostToolUse` / `Notification` / `Stop` | **`600s`**（秒）；超时、非 `2xx` 及非 `2` 退出码均 **fail-open** | **零仓库落盘**：`claude --settings <tmp.json>`（用户手动启动时 fallback 到 `.claude/settings.local.json`） | `claude -p --output-format stream-json --input-format stream-json --include-hook-events` | ① HTTP hook 拦截**必须返回 `2xx` + JSON 响应体**；② **`ExitPlanMode`** 等带交互参数工具返回 `behavior: "allow"` 时**必须携带 `updatedInput`**，否则静默忽略（仅在 `claude` 适配器内处理，绝不泄漏上层） |
| **Codex CLI**<br>`codex` 未安装<br>*(待装 · **M1b**)* | **`.codex/hooks.json`** 中的 **`PermissionRequest`** 与 **`PreToolUse`**（`type: "command"`，`exit 2` 阻断）；传统顶层 `notify` 仅 `agent-turn-complete`（可作 L2 只读降级） | **`600s`**（秒，`SessionEnd` 约 3s）；超时与非 `2` 退出码通常 **fail-open** | 优先试 `-c` 行内覆盖；备选项目级 `.codex/hooks.json` + `.git/info/exclude`（`CODEX_HOME` 需注意 auth 映射） | **`codex app-server`** 官方 JSON-RPC 2.0（`item/commandExecution/requestApproval`、`item/fileChange/requestApproval`）；`exec --json` 仅作 L2 观测 | ① 非托管本地 hook 受 **`/hooks` trust verification hash** 门禁需首次信任；② ⚠️ **`approval_policy = "untrusted"` 已退役报错**（改 `[projects."..."] trust_level = "untrusted"`），`"on-failure"` 已废弃；③ TOML 顶层键须写在任何 `[table]` 之前 |
| **Gemini CLI**<br>`gemini` 未安装<br>*(待装 · **M1b**)* | **`BeforeTool`**（`type: "command"`，`exit 2` 阻断，snake_case JSON）；辅以 `AfterTool` / `Notification`（`ToolPermission`）/ `AfterAgent` | **`60000ms`**（⚠️ **单位为毫秒！仅 60s**，Manifest 须显式设 `timeoutUnit: ms` / `600000`）；非 `0`/`2` **fail-open** | **环境变量零落盘**：`GEMINI_CLI_SYSTEM_SETTINGS_PATH=<tmp.json>`；⚠️ **不支持 `.gemini/settings.local.json`**（GitHub Issue `#25380`） | **`gemini --acp`**（官方二进制内置稳定版 stdio JSON-RPC 2.0，`session/request_permission`；⚠️ `--experimental-acp` 已废弃） | ① `BeforeTool` 运行在内置 Policy Engine **之前**，`default` 模式返回 `allow` 会触发**二次确认**（需 M1b 验 `yolo`/Policy 配合或切换底层 `--acp`）；② `stdout` 严禁任何非 JSON 杂音（否则静默回退 `allow`） |
| **Antigravity CLI**<br>`agy` `1.5.25`<br>*(已装 · **M1a**)* | **`PreToolUse`** 同步 `type: "command"`（`decision: allow \| deny \| ask \| force_ask`）；`PostToolUse` + `Stop`（回合完成）；**无 `PermissionRequest` / `Notification` 事件** | **`30s`**（⚠️ **极短！** 须显式调大如 `600` 并实测上限）；外部资料称超时/非零 **fail-closed**（待 M1a 实测） | **独立 Plugin 隔离**：`.agents/plugins/airtty/{plugin.json,hooks.json}`（`hooks.json` 须在**插件根目录**）+ `.git/info/exclude`，**不改动**用户 `.agents/hooks.json` | **`agy acp`**（官方二进制内置 stdio JSON-RPC 2.0，`session/request_permission`）；`agy -p --output-format stream-json`（`ConversationService` HTTP 仅管元数据/状态，无审批 API） | ① 顶层为**命名 hook 键映射**（**不是** `{"hooks": ...}`！工具事件分组、生命周期事件扁平）；② payload 全 **camelCase**（`protojson`）；③ 进程 CWD 为 `hooks.json` 所在目录；④ ⚠️ **切勿混用 `--dangerously-skip-permissions`**（部分版本绕过 hook） |
| **OpenCode**<br>`opencode` `1.18.15`<br>*(已装 · **M1a**)* | **官方内嵌 HTTP Server + SSE**：`GET /global/event`（`permission.asked`）+ `POST /permission/:requestID/reply`（`once \| always \| reject`），Mac/iPhone 天然双向消除 | 服务端挂起等待回复（无短命令超时；待 M1a 验是否存在 idle timeout） | **零仓库落盘**：`opencode --port <ephemeral> --hostname 127.0.0.1` + 随机 `OPENCODE_SERVER_PASSWORD`（Basic Auth）；配置覆盖用 `OPENCODE_CONFIG_CONTENT` | `opencode serve` + `opencode attach <url>`；或 **`opencode acp`**（官方二进制内置 stdio JSON-RPC） | ⚠️ **严格禁止引入 `@opencode-ai/plugin` npm 包及 `permission.ask` hook**（既违背 N7 零第三方/npm 插件铁律，且在 `PermissionNext` 引擎下存在休眠/不触发 bug，Issue `#7006`、`#9229`）；`tool.execute.before` 在权限评估之后运行且仅能 deny |

> [!TIP]
> **ACP 边界再确认（防误解）**：`gemini --acp`、`agy acp`、`opencode acp` 均为**官方厂商二进制原生内置**的开放 stdio JSON-RPC 2.0 接口（并非第三方服务或外部中继），但在 AirTTY 中它**永远只是 `AirTTY Agent Protocol v1` 背后的可选底层 transport**。M1–M4 我们首选 **「原生 PTY + 官方 Hook / SSE」** 保留 100% 交互式 TUI 体验，仅在必要兜底（如 Gemini `default` 二次确认）或 M5 可选只读结构化视图时在适配器内部启用 ACP，上层 UI/编排代码零耦合。*(另注：实测 `claude 2.1.337` 与 `agy 1.5.25` 均已内置 `remote-control`，更凸显 AirTTY 的核心护城河在于 **跨 5 大 CLI 统一主干协议 + Autopilot 一句话编排 + 免公网 P2P Mesh + 120Hz 原生日常终端 + BDP SFTP + 硬件遥测**。)*

#### 跨端阻塞审批与分级自动审批完整时序图（`AirTTY Agent Protocol v1`）

```mermaid
sequenceDiagram
    autonumber
    participant Agent as CLI Agent - 5-CLI L1
    participant Adapter as AgentAdapter (Go stdlib)
    participant Policy as Tiered Auto-Approval Engine
    participant Server as airtty-server Inbox + Outbox
    participant APNs as APNs HTTP/2
    participant Mac as macOS Workbench
    participant iPhone as iPhone Lock Screen / App

    Agent->>Adapter: 官方 HTTP Hook / hook-bridge UDS / OpenCode SSE (或 SSH -R 隧道)
    Adapter->>Policy: 规范化为 approval.requested (ApprovalEnvelope, 零厂商字段)
    Note over Policy: 校验 token -> 匹配 airtty.yaml + 内置安全策略 -> 评估 riskLevel

    alt 快速路径: 命中 Tier A 安全自动审批规则 (只读/搜索/格式化/单测/白名单构建)
        Policy->>Policy: 写入本地 ApprovalLog 审计记录 (decision_source=auto_policy)
        Policy-->>Adapter: approval.resolved (auto_approved)
        Adapter-->>Agent: 原生即时放行 - HTTP 200 / stdout JSON / POST reply once
        Policy->>Mac: IPC 静默刷新已自动放行计数 (零弹窗打扰)
    else 人工升级路径: Tier B 需确认 或 Tier C 高危/产品歧义 (git push / rm / deploy / 密钥)
        Note over Policy: 脱敏截断 -> 生成 approval_id/nonce/expires_at 5min -> 挂起等待
        par 在线直连推送
            Policy->>Mac: IPC approval.requested - 含完整本地预览
        and 云端脱敏同步
            Policy->>Server: WS approval.requested - 仅脱敏摘要, 无源码
            Server->>Server: 持久化 approvals + notification_outbox
            Server->>APNs: category=AI_APPROVAL 或 AI_APPROVAL_HIGH_RISK, collapse-id=apr_{id}
            APNs->>iPhone: 中低危: 允许本次/拒绝/快捷回复 ｜ 高危: 仅拒绝/App内查看全文
        end

        alt 场景 A: iPhone 批准中低危命令或解锁进 App 确认高危命令
            iPhone->>iPhone: 本机 Ed25519 私钥签名 approval_id + allow + nonce + ts
            iPhone->>Server: POST /api/v1/approvals/{id}/decide
            Server->>Server: CAS pending -> approved 幂等防双决
            Server->>Policy: WS 推送签名 decision - 离线则暂存 node_inbox_commands
            Policy->>Policy: 本地验签同账号已审批公钥 + 未过期 + nonce 防重放
            Policy-->>Adapter: approval.resolved (approved, user_mobile)
            Adapter-->>Agent: 原生放行 - HTTP 200 / shim stdout JSON / POST reply once
            par 通知桌面消除
                Policy->>Mac: IPC approval.resolved - 移除徽标与边缘胶囊
            and 通知移动端消除
                Server->>APNs: 静默更新 / collapse-id 撤回通知 + 刷新 Live Activity
            end
        else 场景 B: 超过 expires_at 5min 无人响应 - 早于 CLI 自身 fail-open 超时
            Policy->>Policy: 标记 status=expired (decision_source=timeout_deny)
            Policy-->>Adapter: approval.resolved (expired -> deny)
            Adapter-->>Agent: 主动显式拒绝 - deny JSON / exit 2 / POST reply reject
            Policy->>Server: WS approval.resolved (expired) - 作废该 approval_id
            Server->>Mac: 移除待审批卡片 - 仅保留审计记录
            Server->>iPhone: 迟到点击返回 409 Gone - 仅跳转终端会话不执行
        end
    end
```

### 5.4 `AirTTY Autopilot`、分级自动审批引擎、自有 `airtty.yaml` 与自描述 CLI（N8 锁定）

> **核心理念（N8）：“人用 AI，不是 AI 用人”。** 把“一句话自动编排 + 分级自动审批免守候”做成**默认零摩擦主体验**；手动开多 Tab / 6 窗格分屏保留为 Power-User 模式与随时可钻入的排查逃生舱。

1. **`AirTTY Autopilot` 默认 5 步零摩擦闭环（M2 交付 `Autopilot Lite`，M4 升级可视化跨机 DAG）**：
   - **① 一句话目标输入**：用户在 `⌘T` / 顶栏快捷框 / 手机端 / CLI 输入 1 句自然语言目标（+ 可选 `--on <node|auto>`）。
   - **② 智能分流 + 1 张紧凑计划卡**：简单单点任务直接执行；多模块任务由 Planner 自动拆解为 **1 张紧凑计划卡**（子任务列表、并行 vs 串行依赖关系、建议目标节点与 CLI），用户 **1 键点击 Start**（亦可在 `airtty.yaml` 开启免守候 `autoStartMulti: true`）。
   - **③ 全自动建环境与上下文交接（零手动复制粘贴）**：`airtty-netd` 自动创建 Git 分支 / Worktree（`This Mac` 走 APFS `clonefile(2)`），在本地或远端节点并行拉起终端与 Agent；上游子任务进入 `turn.completed` 后，编排引擎自动提取 **`上游结论摘要 + diff 指针 + 测试输出`** 注入下游 Worker 的启动上下文。
   - **④ 有界自愈重试循环（Bounded Self-Healing Retry）**：当子任务单测或构建命令失败时，自动将失败摘要与关键日志回传重试，默认 **2–3 次有界上限**（配 `maxRetries` 与时长/Token 熔断）；常规报错自动修复不扰民，**仅在耗尽重试、遇到不可恢复冲突或硬环境缺失时才打断用户**。
   - **⑤ 1 份统一验收摘要（Unified Acceptance Summary）**：整次 `Run` 结束后合并输出 **1 张验收卡**（最终结论 + 单测/构建通过状态 + 自动自愈次数 + 合并 Diff 概览 + 自动审批审计计数 + 关键决策），支持 **1 键合并 / 开 PR** 并同步推送 iPhone；用户仅需在想看细节时点击任一子任务钻入原始 120Hz 终端逃生舱。

2. **分级自动审批策略引擎（Tiered Auto-Approval Policy Engine｜M1a 提前落地）**：
   彻底解决“默认 YOLO 不安全、纯 Approve-first 要手动点 20 次 `y/n`”的两难：

   | 策略层级 | 默认处置 | 典型覆盖范围 | 审计与推送 |
   | :---: | :---: | --- | --- |
   | **Tier A · 自动放行** | **静默 Auto-Approve** | 只读文件/目录浏览、代码搜索（`rg`/`grep`/`find`/`git status`/`git diff`/`git log`）、Worktree 内安全文件操作、代码格式化/lint、单元测试、仓库白名单内的构建命令 | 写入本地 `ApprovalLog`（`decision_source=auto_policy` + 命中 `policy_rule_id`），工作台静默累加计数，**零弹窗 / 零手机推送** |
   | **Tier B · 作用域确认** | 按工作区策略自动或推 **`AI_APPROVAL`** | 安装新依赖（`npm/pnpm/pip/cargo add`）、修改构建/CI 配置、首次触发的非白名单本地脚本、跨模块大范围重构 | 可选“本工作区后续同类放行”；需确认时推 Mac 内联条 / iPhone 锁屏快捷审批 |
   | **Tier C · 强制人工升级** *(硬红线，不可被默认规则绕过)* | **必须人工签字审批**（高危推 **`AI_APPROVAL_HIGH_RISK`**） | `git push`（尤其 `-f`）、破坏性 `rm` / 删库 / 删分支、部署与发布（`deploy`/`publish`/`terraform apply`）、密钥/凭据/`.env` 与生产配置修改、超出重试上限（> 2–3 次）或预算熔断、产品语义歧义 `DecisionGate` | **高危严禁锁屏直通 `APPROVE_ONCE`**，强制解锁进 App 查看完整命令与 diff 后以 Ed25519 签名确认 |

3. **自有单一仓库声明式配置（`<repoRoot>/airtty.yaml`，独立规范，不兼容第三方配置）**：
   ```yaml
   version: 1
   defaultBranch: main
   defaultAgent: claude          # 可选：shell | claude | codex | gemini | agy | opencode
   copyFiles: [".env.local", ".claude/settings.local.json"]
   apfsCloneDirs: ["node_modules", ".venv"]   # 仅 macOS APFS 生效
   hooks:
     setup: "pnpm install --offline || true"
     archive: "docker compose -p $AIRTTY_WORKTREE_SLUG down"
   gateRemovalOnArchiveHook: true
   autoApproval:                 # M1a 分级自动审批策略（与内置安全默认叠加）
     preset: balanced            # strict | balanced（严禁默认 yolo）
     allow:
       - "read:*"
       - "search:*"
       - "shell:go test ./..."
       - "shell:pnpm test"
       - "shell:pnpm lint"
       - "shell:pnpm build"
     ask:
       - "shell:pnpm add *"
     alwaysEscalate:             # 即使仓库自定义也不允许降级内置 Tier C 红线
       - "git:push*"
       - "shell:rm -rf *"
       - "deploy:*"
       - "edit:secrets/**"
   autopilot:                    # M2 Autopilot Lite 默认参数
     autoStartSimple: true
     autoStartMulti: false       # true = 免点计划卡直接开跑
     maxRetries: 3               # 有界自愈重试上限
     maxRunMinutes: 45
   ```
   *安全约束*：首次打开仓库时展示 `setup`/`archive` 命令原文 **及 `autoApproval.allow` 放行规则差异（高风险通配符如 `shell:*` 显式标红警告）**，并计算 SHA-256 存入 `WorkspaceStore.sqlite` 信任表（`TrustedConfigHash`）；文件变更后须重新确认，防止恶意 PR 植入钩子或偷扩自动审批白名单。
4. **Worktree 生命周期管理（`This Mac` + 远端节点统一）**：
   - `Create`：`git worktree add -b <branch> <path> <base>`；`This Mac` 对 `apfsCloneDirs` 执行 `clonefile(2)`（`cp -c`）瞬时零空间克隆；远端经 SSH/`airtty-netd` 执行同等命令。
   - `Sleep（休眠保活）`：发送优雅退出给空闲 PTY 释放内存，**保留 `resume_record`**（分支、worktree 路径、Agent 会话 ID、最后摘要），卡片变灰，点击原地唤醒。
   - `Close / Delete（级联清理）`：**脏目录硬保护**（存在未提交改动或未推送 commit 时拒绝静默删除，需强制确认）；若 `gateRemovalOnArchiveHook: true`，`archive` hook 非零退出时阻断删除。
5. **自描述 `--json` CLI（`airtty`，统一终端与编排命令）**：
   - 二进制内嵌权威 Markdown 指南：`airtty skills get cli`、`airtty skills get orchestration --full`（注入 `AIRTTY_CLI_COMMAND` 环境变量供终端内 Agent 自动调用）。
   - 所有命令默认人类可读，带 **`--json`** 输出**紧凑单行 JSON**（流式命令输出 NDJSON），统一字段 `{ok, data, error, protocolVersion}`；所有落点参数统一使用 **`--on <node|auto>`**（省略时默认 `local` 即 `This Mac`）：
     - `airtty hook-bridge <claude|codex|gemini|agy> <event>`（纯 Go stdlib 内部静态 command shim，供 `AgentAdapter` 复用 `c.sock` 阻塞审批，M1a）
     - `airtty policy list|check "<cmd>" [--ws <id>] [--json]`（分级自动审批策略演练与审计查询，M1a）
     - `airtty autopilot "<goal>" [--on <node|auto>] [--yes] [--max-retries 3] [--json]`（一句话目标自动规划、执行、自愈与输出验收摘要，M2）
     - `airtty node list|score|metrics [--json]`（直接返回 `NodeDispatchScore` 与连接层级 Tier 1/2/3，M2）
     - `airtty term new|list|read|send|wait|attach|detach|close [--on <node|auto>] [--ws <id>] [--cmd <shell|agent>] [--screen] [--for idle|approval] [--json]`（统一终端与 Agent 会话操作，M2）
     - `airtty ws create|list|sleep|wake|archive|handoff [--on <node|auto>] --project <id> [--agent <kind>] [--parent <wsId>] [--json]`（M2；`handoff` / `--on auto` M4）
     - `airtty sftp get|put|ls --on <node> <src> <dst> [--resume] [--json]`（M2）
     - `airtty diff summary|comments|reply --ws <id> [--json]`（M3）
     - `airtty run create|status|cancel --strategy autopilot|dag|race [--file run.yaml] [--json]`（M2 基础 / M4 完整 DAG）
     - `airtty dispatch create|list|done --run <id> --on <node|auto> [--depends-on <ids>] [--json]`（M4）
     - `airtty ask --run <id> --gate "<question>" [--timeout 30m] [--json]`（创建 `DecisionGate` 并触发手机 APNs，M4）
6. **三种渐进编排模式（默认 Autopilot，手动模式完整保留）**：
   - **默认主体验：`AirTTY Autopilot Lite`（M2 前移）**：一句话目标 → 自动拆解并行/串行子任务（1 张紧凑计划卡）→ 上游摘要+diff+测试输出自动交接 → 2–3 次有界自愈重试 → 1 份统一验收摘要推手机。
   - **Power-User 同题广播竞赛（M2）**：1 句 Prompt 扇出至 2–4 个 Worktree 终端（可混排 `This Mac` 与远端节点、不同 Agent/模型），复用 [TerminalSplitContainer.swift](../App/macOS/Terminal/Session/TerminalSplitContainer.swift#L10-L56) 与 `⌥⌘I` 广播输入并排监控，完成后对比 Diff 择优合并，其余一键清理。
   - **完整可视化跨机 DAG + 父子 Sub-agent + 定时/Webhook/告警 Bots（M4）**：在 M2 `Run / Dispatch` 底座上补齐可视化跨机依赖画布、父子 Worktree 谱系、复杂 `DecisionGate` 门控、长任务一键跨机热交接，以及 Cron / Webhook / 监控告警触发的只读 AIOps 排障 Bot。

### 5.5 SFTP 与外部编辑器闭环

| 改造点 | 现状与源码位置 | 目标改造 |
| --- | --- | --- |
| **1. `WorkspaceFileProvider` 统一抽象** | [SSHSFTPPane.swift](../App/macOS/SFTP/Views/SSHSFTPPane.swift#L6-L108) 仅绑定 `SSHSFTPSession` 且硬依赖 `hostState: HostState`（`L8`） | 在 `SSHMonCore` 定义 `WorkspaceFileProvider` 协议，提供 3 个实现：① `LocalFileProvider`（`FileManager` 直读 + `NSWorkspace` 原地打开，零 staging）；② `RemoteSFTPFileProvider`（标准 SSH `PoolLaneBulk`）；③ `MeshPeerSFTPFileProvider`（`PEER_SFTP` + `ResumableStream`）。移除 `SSHSFTPPane` 对 `HostState` 硬依赖 |
| **2. 打破每主机 SFTP 单例** | `AppModel.sftpSessions: [UUID: SSHSFTPSession]`（[AppModel.swift](../App/macOS/App/AppModel.swift#L51)）按 `hostID` 唯一索引 | 底层 SFTP 传输连接按 `nodeID` 池化复用；UI 文件抽屉状态按 **`workspaceID` / `sessionID`** 独立实例化（各自维护 `rootAnchorPath = worktreePath ?? cwd`、`currentPath`、`backStack`、`selection` 与“锁定在 Worktree 内”开关） |
| **3. 补齐 SFTP 上传断点续传** | 下载已支持 SHA-256 `.sshmon-part-*` 续传（[SFTPStreamClient+Download.swift](../Packages/SSHMonKit/Sources/SSHMonCore/SFTPClient/SFTPStreamClient+Download.swift#L8)），但 **上传硬编码 `openTruncate`**（[SFTPStreamClient+Transfer.swift](../Packages/SSHMonKit/Sources/SSHMonCore/SFTPClient/SFTPStreamClient+Transfer.swift#L24)） | 下载/上传临时前缀统一切换 `.airtty-part-*` / `.airtty-up-<sha6>`：上传前 `stat` 查询已写偏移，带 `openWrite | openCreate`（去 `openTruncate`）从 offset 续写，写完校验大小后通过 `posix-rename@openssh.com` 原子替换目标文件（大产物/模型权重断网不重传） |
| **4. MAS 沙盒 staging 路径修复** | [SFTPExternalEditManager.swift](../App/macOS/SFTP/QuickLook/SFTPExternalEditManager.swift#L86) 默认 `/tmp/sm-edit-\(getuid())` | `#if SSHMON_MAS` 下改用容器 `FileManager.default.temporaryDirectory.appendingPathComponent("edit-stage")`；扩展 [SFTPExternalEditManager+EditorLineJump.swift](../App/macOS/SFTP/QuickLook/SFTPExternalEditManager+EditorLineJump.swift#L14-L51)（已内置 Cursor / VS Code / VS Code Insiders / Zed / Windsurf / Sublime Text 4），新增 **Xcode（`xed --line`）** 与 **Antigravity** 支持 |
| **5. Direct 轨道临时端口转发修复** | [AppModel+TerminalFeatures.swift](../App/macOS/Terminal/Session/AppModel+TerminalFeatures.swift#L364-L372) `startMeshDirectPortForward` 仅调用 `InProcessSSHClient.current()` | 优先路由到活跃的外部 `airtty-netd` Unix socket 控制面（`POST /v1/forwards/start`），仅 MAS 轨道走 `InProcessMeshIPCClient` |
| **6. iOS SFTP 体验补强** | [MobileSFTPBrowserSheet.swift](../App/iOS/SFTP/MobileSFTPBrowserSheet.swift#L125) 单并发传输阻塞上传按钮 | 允许独立队列后台并发（2 路）+ 行内只读代码/Markdown/JSON 语法高亮快速预览 |

### 5.6 Mesh Server / APNs / Live Activity 升级

1. **Session Event Inbox 表与接口（`mesh/server`，极轻部署：`1 vCPU / 1 GB RAM`）**：
   - 新增 GORM 表：`workspaces`、`session_events`（单调 `seq` 游标，统一承载 `AirTTY Agent Protocol v1` 的 6 类脱敏 `AgentEvent`）、`approvals`、`node_inbox_commands`（15min TTL，存 Ed25519 签名决策，目标节点离线重连后投递）、`notification_outbox`（持久化指数退避重试 `1s→5s→30s→2m→死信`，替代当前重启即丢的纯内存 `chan alertDispatchJob(256)`，见 [alerts.go](../mesh/server/alerts.go#L41)）。
   - 新增 REST：`POST /api/v1/sessions/events`、`GET /api/v1/inbox?sinceSeq=`、`POST /api/v1/approvals/{id}/decide`、`GET /api/v1/workspaces`。
   - `/ws/signal` 新增信封：`agent_event`（含 `session.started` / `turn.working` / `approval.requested` / `approval.resolved` / `turn.completed` / `turn.failed`）、`approval_decision`、`autopilot_summary`（统一验收摘要推送）。
2. **可操作 APNs 审批通知与验收摘要（按风险等级分 Category）**：
   - 改造 [apns.go](../mesh/server/apns.go#L44-L50) 写死的 `APNsPushPayload`，增加 `category`（中低风险 `AI_APPROVAL` / 高危命令 `AI_APPROVAL_HIGH_RISK` / 验收摘要 `AUTOPILOT_SUMMARY`）、`thread-id: "sess_<id>"`、`apns-collapse-id: "apr_<id>"`、`mutable-content: 1` 及 `{workspaceID, nodeID, sessionID, approvalID, riskLevel, expiresAt}`。因常规操作已由 **分级自动审批引擎（N8）** 在节点侧静默放行，APNs 仅推送真正高信噪比的拍板请求与最终验收结论。
   - iOS [PushNotificationCoordinator.swift](../App/iOS/PushNotificationCoordinator.swift#L8-L103) 注册三个 `UNNotificationCategory`：
     - `AI_APPROVAL`（`low`/`medium`）：`APPROVE_ONCE`（`.authenticationRequired` 需解锁）、`DENY`（`.destructive`）、`QUICK_REPLY`（`UNTextInputNotificationAction`）；点击通知主体直接跳转终端会话。
     - **`AI_APPROVAL_HIGH_RISK`**（`high`/`critical`，如 `rm -rf`/`git push -f`/`sudo`/`chmod 777`/`curl | sh`）：**严禁提供 `APPROVE_ONCE` 锁屏直通按钮**，仅提供 `OPEN_IN_APP`（`.foreground`，解锁进 App 查看完整命令与 diff 后确认）与 `DENY`（`.destructive`）。
     - **`AUTOPILOT_SUMMARY`**（`Autopilot` 统一验收摘要 / 自愈耗尽通知）：`OPEN_SUMMARY`（`.foreground`，直达验收卡与合并 Diff / 一键 PR）与 `OPEN_TERMINAL`（钻入原始终端逃生舱）。
   - 扩展双端深链路由器（[ApplicationDelegate.swift](../App/macOS/App/ApplicationDelegate.swift#L166) 与 [MobileAppModel.swift](../App/iOS/MobileAppModel.swift#L115)）：统一新 scheme **`airtty://session/<id>`**、`airtty://workspace/<id>`、`airtty://approval/<id>`、`airtty://node/<id>`，冷启动 / 未登录 / 已归档 / 已有终端四路径全覆盖。
3. **ActivityKit Live Activity 远端 Push 升级**：
   - `push_device_tokens` 表增加 `token_kind`（`alert | live_activity_update | live_activity_start`）与 `activity_id`。
   - [MobileLifecycleCoordinator.swift](../App/iOS/Lifecycle/MobileLifecycleCoordinator.swift#L403) 将 **`pushType: nil` 升级为 `pushType: .token`**，监听 `activity.pushTokenUpdates` 上报服务端；`apns.go` 新增 `apns-push-type: liveactivity` + `content-state` 通道。
   - 扩展 [MobileTerminalLiveActivityAttributes.swift](../App/Shared/iOS/LiveActivity/MobileTerminalLiveActivityAttributes.swift#L7) 与 [IOSTerminalLiveActivityWidget.swift](../App/Widgets/iOS/Views/IOSTerminalLiveActivityWidget.swift#L6)：新增 `sessionID`、`titleRedacted`、`agentKind`、`waitingCount`、`staleAt`，`widgetURL` 改为精准直达 `airtty://session/<sessionID>`。
4. **双向 Webhook 与 `AlertNotifier` 扩展**：
   - 出站：实现 [alerts.go](../mesh/server/alerts.go#L63) 的 `AlertNotifier` 接口，新增通用 Webhook（HMAC-SHA256 签名）、Slack、飞书、钉钉驱动，同时推送监控告警与待审批事件。
   - 入站：`POST /api/v1/triggers/{id}`（HMAC 校验 + per-trigger secret + 速率限制），对接 GitHub CI 失败 / Sentry 异常，向已签名授权的目标 `Node` 派发受控工作区。
5. **双端协议版本握手**：
   - 在 `mesh/proto` 定义 `ProtocolVersion` 与 `MinCompatibleProtocolVersion`，在 `/ws/signal` 握手与 QUIC `StreamOpenRequest` 中携带并运行 `EvaluateCompat()`；遇到不兼容破坏性升级时在 Swift/WPF 客户端展示显式 `ProtocolUpgradeRequiredView`，避免静默崩溃或审批错乱。

### 5.7 前置安全、稳定性与遗留代码审计修复（M0 必须先堵住）

| 严重度 | 问题 | 精确源码位置 | 修复方案 |
| --- | --- | --- | --- |
| **P0 安全** | 关闭 `AllowHostPTY` 自策略 kill-switch 时只终止了 `StreamPeerSFTP`，**遗漏调用 `d.ptyManager.CloseAll()`**，已存活的远程 Shell/Agent PTY 会继续运行 | [daemon.go](../mesh/netd/daemon.go#L771-L773)（`CloseAll` 仅在 [daemon.go](../mesh/netd/daemon.go#L602) 停进程时调用） | 在 `L771` 分支中无条件增加 `if d.ptyManager != nil { d.ptyManager.CloseAll() }` 并补单测 |
| **P0 安全** | `revokedGrants` / `revokedShares` **仅存内存 map**；且 `GrantTicket` 在 `grant.ExpiresAt == nil` 时签出 `ExpiresAt = 0`（永不过期），节点重启或离线错过撤销通知后可在零服务端 `SMLD` 局域网直连下被重放 | [daemon.go](../mesh/netd/daemon.go#L283-L284)、[daemon.go](../mesh/netd/daemon.go#L1292)、[server.go](../mesh/server/server.go#L630) | ① `netd` 原子持久化 `revocations.json`（`0600`）并在 `/ws/signal` `peers_snapshot` 增量同步撤销表；② `GrantTicket` 强制 **1–24h 短 TTL**，在线随节点列表自动续签 |
| **P0 隐私** | 未跟踪文档及 8 个已 git 跟踪文件明文暴露同前缀公网 IP（`139.224/16`） | 未跟踪：[IOS-WATCH-REDESIGN.md](archive/ios-watch/IOS-WATCH-REDESIGN.md#L35)（`L35, L73`）；已跟踪：[WINDOWS-TUN-BYPASS-REVIEW.md](archive/reviews/WINDOWS-TUN-BYPASS-REVIEW.md)、`deploy/caddy/` [README.md](../deploy/caddy/README.md)、[MobileSettingsPreviews.swift](../App/iOS/Settings/MobileSettingsPreviews.swift)、[tun_bypass_test.go](../mesh/netd/tun_bypass_test.go)、[tun_bypass_windows_test.go](../mesh/netd/tun_bypass_windows_test.go)、[TunBypassAndMigrationTests.cs](../windows/tests/SSHMon.Tests/TunBypassAndMigrationTests.cs)、[SSHMonitorArgumentsTests.swift](../Packages/SSHMonKit/Tests/SSHMonSSHMacTests/SSHMonitorArgumentsTests.swift)、[WatchTransportTests.swift](../Packages/SSHMonKit/Tests/SSHMonSharedTests/WatchTransportTests.swift) | M0 统一替换为 RFC 5737 示例 IP（`203.0.113.10` / `198.51.100.10`）并补单测回归；若仓库对外公开，须额外评估 git history scrub 与源站防火墙策略 |
| **P1 稳定** | `HANDOFF.md` 挂起 **5 项 `netd` 全量竞态偶发失败**（超时与 `unauthorized caller`）及 SwiftPM `SSHMonSSHMacTests` **`SIGPIPE`（退出码 141）** | [HANDOFF.md](../HANDOFF.md#L21-L22)、[HANDOFF.md](../HANDOFF.md#L42-L43) | 定位竞态根因（避免仅靠重试掩盖），在 Go/Swift 测试 harness 中排查管道 `SO_NOSIGPIPE`/`SIG_IGN`，跑通完整 `-race` 与 `swift test` / `xcodebuild test` / iOS `--run-ios-unit-tests` |
| **P1 启动** | [macOS-Info.plist](../Config/macOS-Info.plist#L25-L26) 硬编码 **`LSUIElement = true`**（与 `ApplicationDelegate.swift#L84` 双重隐藏 Dock） | [macOS-Info.plist](../Config/macOS-Info.plist#L25-L26) | M1 翻转主工作台时同步移除或设为 `<false/>`，避免冷启动闪现隐身态 |
| **P1 治理** | **双 Windows 目录 + 多个已废弃实验目录并存**易造成 AI/协作者误改：`sshmon-windows/`（`src/` 非测试 6,114 LOC / 20 `.cs`；含 `tests/` 6,295 LOC / 21 `.cs`，`.gitignore` 嵌套仓）、`watch-agent/`（418 LOC）、`assets/watch/`（2 PNG / **2.74 MiB**）、`channel-core/`（14,837 LOC 暂停原型）、`experiments/`（17 文件） | 见第 8.4 节精确路径表 | **N2 已锁定方案 A**：明确 `windows/`（45,849 LOC 非测试）为唯一主仓 Windows 客户端；M0 打 `archive/pre-vnext-legacy` tag 后删除上述死目录并移出本地 `sshmon-windows/`（保留并重命名 `WatchCatalog.swift` → `HostSnapshotCatalog.swift`） |
| **P2 文档** | `WINDOWS-TUN-BYPASS-REVIEW.md` R1+R2 代码**已全部合入 HEAD**（见 [tun_bypass_windows.go](../mesh/netd/tun_bypass_windows.go#L30-L218)、[tun_bypass.go](../mesh/netd/tun_bypass.go#L589-L601)、[magicsock.go](../mesh/netd/magicsock.go#L557-L575)、[daemon.go](../mesh/netd/daemon.go#L2970)）但文档仍称“未改代码”；`mesh/CONTRACT.md` 严重滞后 | [WINDOWS-TUN-BYPASS-REVIEW.md](archive/reviews/WINDOWS-TUN-BYPASS-REVIEW.md)、[CONTRACT.md](../mesh/CONTRACT.md#L100-L127) | **脱敏 IP 后**标记已修复并归档，补完 Windows 三场景实机验收（PPPoE / Clash TUN / sing-box `strict_route`）；同步更新 `CONTRACT.md`；清理 [go.mod](../mesh/go.mod#L17-L28) 残留未用的 `mattn/go-sqlite3` |

---

## 6. 多端信息架构与核心界面设计

> **核心交互铁律（D4 锁定）**：**绝不把「AI」与「普通终端」拆成两个模式、两个 Tab 或两种用户人格。** 每一个会话 / 分屏窗格永远是同一个原生终端；`This Mac` 永远是默认置顶的一等节点，远端 SSH / Jump / Mesh 主机是完全平权的同级执行节点。当终端内运行 Agent CLI 时，控件**就地渐进浮现**；退出 Agent 回到 Shell 后**静默收起**。

### 6.1 macOS 主工作台（默认 `.regular` 窗口）

将 `WorkspaceColumn`（[PanelPreferences.swift](../Packages/SSHMonKit/Sources/SSHMonCore/Models/PanelPreferences.swift#L31)）的固定三列 `monitor | terminal | sftp` 升级为 **`Sidebar | MainStage | CompanionDrawer`** 架构：

```text
+---------------------------------------------------------------------------------------------------+
| ● ● ●  [AirTTY]    ● 2 待处理   [⌘O / 一句话 Autopilot 或命令面板...]   [⌘T 新建] [1|2|4|6] [右栏]|
+----------------------+---------------------------------------------------+------------------------+
|  [待处理 Inbox (2)]  | [✨ Autopilot: Auth 重构] [● feat/auth @Mac] [+]   | [文件] [Diff] [遥测]   |
|  ! git push (高危)   +---------------------------------------------------+------------------------+
|  ✅ fix/sftp 验收卡  | ⚠️ 仅升级高危 · Claude · Tier C (已自动放行 14 项) | 🔒 锁定 Worktree 根    |
|                      | $ git push origin feat/auth                       | /wt/feat-auth          |
|  ── 节点与工作区 ──   | [允许本次 (⌘⏎)] [拒绝 (⎋)] [查看审计] [5:00]      | ▾ src/                 |
|  ▾ 💻 This Mac   32% +---------------------------------------------------+   ▸ auth/              |
|    ▾ sshmon          |  ~/wt/feat-auth (main+3) · claude · Protocol L1   |   M token.go  +42 -8   |
|      ✨ auth-run 3/3 |  > (简单直跑 / 多模块先出1张紧凑计划卡 -> 1键启动; |   A revoc.go  +96      |
|      ● feat/auth ⏳  |     完成后出1份统一验收摘要; 单终端随时钻入排查)   | ▸ tests/               |
|      ✓ fix/sftp  3m  |  ┌───────────────────┬───────────────────┐        | ────────────────────── |
|      ☾ exp/metal 休眠|  │ Pane 1: claude    │ Pane 2: bash      │        | [Cursor打开] [下载]    |
|    ○ zsh ~/notes     |  │ @This Mac (本地)  │ @gpu-01 (T3 P2P)  │        | [上传(续传)] [转发:3000]|
|  ▾ 🖥 gpu-01 T3  4ms |  │ 120Hz Metal       │ nvidia-smi        │        |                        |
|    ▾ ml-core         |  └───────────────────┴───────────────────┘        | 队列: model.bin 68%    |
|      ● train-v4  🔄  |                                                   | 42.6 MB/s · BDP 8MiB   |
|    ○ nvidia-smi      |  (手动分屏/广播竞赛保留为 Power-User 逃生舱)       |                        |
|  ▾ 🌐 prod-jp T1 SSH +---------------------------------------------------+------------------------+
|    ○ docker logs api | [This Mac · 本地] CPU 32% ▁▃ RAM 18/32G GPU 14% Disk 142G | 0ms | 自动批:14|
|                      +----------------------------------------------------------------------------+
|  ── 编排与触发(M4) ── |                                                                            |
|  ▸ 默认折叠 (可切顶栏)|  (唯一可选伴侣: 屏幕边缘 28×76 pt 审批胶囊, 默认隐藏, 仅高危/异常亮灯)       |
|  ▸ 可视化DAG / AIOps  |                                                                            |
+----------------------+----------------------------------------------------------------------------+
```

- **统一 `⌘T` / Autopilot 启动面板（零模式切换，N8 融入）**：按下 `⌘T`（或点顶栏输入框 / 任一节点右侧 `+`）弹出单一轻量面板：
  1. **一句话 `Autopilot` 目标（默认零摩擦，M2）**：直接输入自然语言目标（+ 可选落点或 `auto`）— 简单任务立即开跑，多模块任务先呈现 **1 张紧凑计划卡**（子任务 + 并行/串行依赖 + 节点）一键启动（可配置免点自动启动）；结束后收口为 **1 份统一验收摘要**（最终结论 + 测试状态 + 合并 Diff + 1 键合并/开 PR），随时可点开任一原始终端钻入排查；
  2. **手动终端 / Worktree（Power-User 保留）**：选择执行节点（默认 **`This Mac`**，标注 `T1 SSH 零安装` / `T2 SMLD 局域网` / `T3 Mesh`）、目录或新建 Git Worktree、启动命令（登录 Shell / 5 大 CLI / 2–4 分屏跨机竞赛）。
- **渐进增强与静默自动审批**：普通 Shell 与 Agent CLI 共享同一棵节点树、同一组 Tab、同一个 6 窗格跨机分屏容器、同一键 `⌥⌘I` 广播输入与同一套右侧文件/遥测抽屉。常规只读/搜索/格式化/单测由 **分级自动审批引擎（M1a）** 静默放行，底部状态栏仅低调展示 `自动批: 14`（点击可查完整审计日志）；无任何“隐藏 AI / 纯运维模式”双轨设置；`待处理` 计数为 0 时自动收起为单行安静徽章。
- **侧栏简洁度与 M4 编排入口（N4 已锁定：先做后调）**：**M1–M3 期间侧栏不预留重型 `编排与触发` 区块**（M2 `Autopilot Lite` 发起入口复用顶栏/`⌘T`，生成的子工作区自然折叠归组在对应项目树下，零视觉噪音）；M4 上线完整可视化 DAG / 定时 / Webhook / AIOps Bots 时落位在左栏底部**默认折叠区**，同步提供命令面板（`⇧⌘P`）/ 顶栏快捷入口与布局配置开关，后续可一键切换为顶栏 Popover。
- **快捷键冲突修复**：保留现网主菜单 **`⌘K` = 清屏**（[ApplicationDelegate+MainMenu.swift](../App/macOS/App/ApplicationDelegate+MainMenu.swift#L244)），全局命令面板统一使用 **`⇧⌘P` / `⌘O`**（`L195-202`），修正 `SSHMON-MASTER-PLAN.md:341` 与 `SSHMON-ROADMAP.html:223` 中的原型冲突；`⌘T` 统一新建终端/工作区、`⌘J` 跳至下一个待审批会话、`⇧⌘G` 切 Diff 审查、`⇧⌘E` 切文件/SFTP、`⌃⌘S` 切遥测抽屉。

### 6.2 iPhone / iPad 随身遥控驾驶舱

- **iPhone 极简 4-Tab 导航（替换 [SSHMonIOSApp.swift](../App/iOS/SSHMonIOSApp.swift#L251-L301)，零「任务 vs 终端」割裂）**：
  - **`待处理`（默认首页，极低噪音）**：常规命令已被分级自动审批引擎吸收，badge 仅聚合 **真正高危/歧义审批 + `Autopilot` 统一验收摘要 + 自愈耗尽/关键告警**；**空态或列表下方直接展示「最近活跃终端」快捷续接 + 一句话 `Autopilot` 语音/文本入口 + `+ 新建终端`**，杜绝空白死屏。
  - **`终端`（唯一会话与工作区入口）**：聚合 `This Mac` 与全部远端节点上的 Worktree 与普通终端（支持按节点或最近活跃分组、一键筛选“仅看运行中/待审批”）。**绝不把“AI 任务”和“普通终端”拆成两个 Tab**；跑了 Agent 的终端卡片自动带状态胶囊与 Diff 角标。
  - **`节点`**：`This Mac` + 全部 Tier 1（零安装 SSH）/ Tier 2（局域网 `SMLD`）/ Tier 3（跨网 `airtty-netd`）主机、P2P/中继延迟与嵌入式遥测快照，一键直开终端 / SFTP 文件 / 端口转发 / 新增主机。
  - **`设置`**：账号、Mesh 组网与设备审批、分级自动审批安全策略、SSH 密钥/跳板、外观与双语。
  - *(iOS 26+ 保留 Apple HIG 原生独立 `role: .search` 搜索 Tab，一键搜会话、Worktree、节点与 Snippet，底栏永不拥挤折叠。)*
  - **1 屏核心流**：锁屏/灵动岛仅收到高信噪比通知 → 点 `[允许本次]`（中低危需解锁；高危仅 `[App内查看]` / `[拒绝]`）或查看 **`Autopilot` 统一验收摘要**（一键合并/开 PR） → 仅在需要排查时钻入只读 120Hz CoreText 终端（不破坏 Mac 尺寸）→ 必要时点「接管输入」抢占写锁 + 底部 **快捷回复输入框 / 语音听写** → 一键拉起 [MobileSFTPBrowserSheet.swift](../App/iOS/SFTP/MobileSFTPBrowserSheet.swift#L11) 看产物或 [MobilePortForwardSheet.swift](../App/iOS/PortForward/MobilePortForwardSheet.swift#L10) 用 `SFSafariViewController` 预览 `localhost` 页面 → 切 `Diff` 看只读变更摘要。
  ```text
  +-----------------------------+    +-----------------------------+
  | 9:41  [灵动岛: ●2 ⏳1]  5G  |    | < feat/auth · @This Mac P2P |
  | 待处理 (2)           [+新建] |    | [终端] [Diff +138/-8] [文件]|
  +-----------------------------+    +-----------------------------+
  | ⚠️ 高危审批 · feat/auth     |    | 👁 仅观察 (Mac 主控中) [接管]|
  | @This Mac · Tier C · 4:12   |    | ─────────────────────────── |
  | $ git push origin feat/auth |    | CoreText 120Hz 终端流       |
  | [拒绝]  [App内查看全文确认] |    | > auto-approved 14 safe ops |
  +-----------------------------+    | > tests passed (42/42)      |
  | ✅ Autopilot 验收 · fix/sftp|    | > http://localhost:5173 ↗   |
  | 3/3 完成 · 自愈1次 · 42/42✓ |    |   (点击一键 Mesh 预览网页)   |
  | [看Diff] [钻终端] [合并/PR] |    +-----------------------------+
  +-----------------------------+    | [快捷输入 / Prompt...] [🎤] |
  | [✨ 一句话 Autopilot...] [🎤]|    | Ctrl  Tab  Esc  片段  粘贴  |
  | ── 最近活跃终端 ──          |    +-----------------------------+
  | ● train-v4 · @gpu-01 T3 🔄  |
  | ○ docker logs · @prod-jp T1 |
  +-----------------------------+
  | 待处理 | 终端 | 节点 | 设置 |
  +-----------------------------+
  ```
- **iPad 布局**：Regular 宽度采用三栏可折叠工作台（统一节点/工作区树 + 终端 + 伴侣抽屉）；扩展 [TerminalSplitWorkspaceView.swift](../App/iOS/Terminal/TerminalSplitWorkspaceView.swift#L9) 与 [TerminalStore.swift](../App/iOS/Stores/TerminalStore.swift#L8) 的 `SplitWorkspaceMode`，在现有 `.single` / `.sideBySideTerminals` / `.telemetryAndTerminal` 基础上新增 **`.diffAndTerminal`** 与 **`.sftpAndTerminal`**。

### 6.3 Windows 客户端与 Web 控制台边界

- **Windows（仅主仓 `windows/`，45,849 LOC 非测试 / 48,303 LOC 含测试 C#）**：
  - M0–M4 期间通过共享 Go `airtty-netd.exe` 先自动获得**作为被控执行节点**的能力（Mac/iPhone 经 Mesh 跨机派发 ConPTY 终端与 Agent 会话、SFTP、指标采集）。
  - M5 对齐 Windows 桌面 GUI 工作台：`WorkspaceWindow` 引入统一 `Node → Project → Workspace → Session` 侧栏、升级 `MeshPeerPtyTransport` 支持 `PTYFrameControl(8)`/`PTYFrameDetach(9)`、去除 [MeshDaemonController.cs](../windows/src/SSHMon.Core/Mesh/MeshDaemonController.cs#L232-L233) 的 `--watch-ppid`。
  - `.gitignore` 中的嵌套 `sshmon-windows/`（`src/` 非测试 6,114 LOC / 20 `.cs`；含 `tests/` 6,295 LOC / 21 `.cs`）正式移除出工作树（见第 8.4 节）。
- **Web 控制台（`mesh/web/`，[index.ts](../mesh/web/src/router/index.ts#L6-L75)）**：
  - 严守 **控制面边界**：仅负责账户注册/登录、Passkey/TOTP 2FA、设备节点审批、共享码、中继配额、Webhook 密钥管理、团队审计日志与计费。**坚决不做 Web 终端、Web SFTP 或 Web Diff IDE**。

### 6.4 Apple Watch 现状说明

依据 [check-apple-standards.sh](../scripts/check-apple-standards.sh#L178-L236) 硬失败门禁与 [README.md](../README.md#L25)，**Apple Watch 目标已从本仓库彻底移除**。本方案删除了 `SSHMON-MASTER-PLAN.md` 中全部 11+ 处（含标题共 12 处功能引用）Watch 交付承诺与 Pro 卖点；iPhone 锁屏可操作 APNs 通知可通过 watchOS 系统自带通知镜像获得基础提醒与按钮，原生 Watch App 若未来重启需作为独立项目单独立项并通过门禁评审。

---

## 7. 顺序实施路线图（M0–M5，先打差异化护城河）

### 7.1 已锁定执行顺序与 v2.0 → v3.0 → v4.0 → v4.1 工期演进对照（D3 + N6 + N7 + N8 + N9）

已锁定严格按 **`M0 → M1 → M2 → M3 → M4 → M5`** 顺序推进：**先 M2（跨机 Worktree + `Autopilot Lite` + 手机免公网锁屏审批 + SFTP 上传续传，打差异化护城河）再 M3（原生 Diff 审查 + PR/CI）**。
- v3.0 通过砍掉 Orca 集成（D5）与老用户双模式迁移（D4）省出 `2–3 周`；
- v4.0 依据 N6 将首批 Tier-1 升级为全量 5-CLI（`+1 ~ +1.5 周`）；
- **v4.1 依据 N7 + N8 + N9 做结构性前移与协议加固**：① **M1a** 提前合入 **`Tiered Auto-Approval Policy Engine`（分级自动审批策略引擎）** 与 **`AirTTY Agent Protocol v1` Manifest / Golden Fixtures** 契约体系（诚实增加 **`+0.5 周`**，`3.5–4.5 周 → 4–5 周`），尽早消灭本机连续点 20 次 `y/n` 守候；② **M2** 前移 **`AirTTY Autopilot Lite`**（一句话拆任务 + 上游摘要/diff/测试自动交接 + 2–3 次有界自愈重试 + 统一验收摘要推 iPhone）及 **Tier 1 SSH `-R` 反向审批隧道**（诚实增加 **`+0.5 ~ +1 周`**，`3.5 周 → 4–4.5 周`）；③ **M4** 相应收窄为**完整可视化跨机 DAG 图 + 长任务热交接 + 定时/Webhook/告警 AIOps Bots**（诚实缩减 **`-0.5 ~ -1 周`**，`3.5–4.5 周 → 3–3.5 周`，与 M2 增幅精确抵消）。最终 **`M0–M2` 为 `10–11.5 周`，`M0–M4` 总计 `15.5–18 周`**（较 v4.0 仅净增 **`+0.5 周`**，较 v2.0 仍净省 **`0.5–1 周`**）：

| 阶段 | v2.0 估算 | v3.0 估算 | v4.0 估算 | **v4.1 终稿** | 较 v4.0 变化 | 较 v2.0 变化 | v4.1 删减 / 新增 / 前移的关键范围项 |
| --- | :---: | :---: | :---: | :---: | :---: | :---: | --- |
| **M0 · 底座安全、测试与品牌切换** | 2 周 | 2 周 | 2 周 | **2 周** | `0` | `0` | N1 锁定 `AirTTY` 暂定标识符集中常量化（`xcconfig` / Go 常量，含 `AT-XXXX-XXXX` 共享码）；N2 锁定打 `archive/pre-vnext-legacy` tag 后删除遗留死目录 |
| **M1 · 独立守护进程 + 协议 v1 + 分级自动审批 + 5-CLI** | 3–4 周 | 2.5–3 周 | 3.5–4.5 周 | **4–5 周**<br>*(M1a `3–3.5` + M1b `1–1.5`)* | **`+0.5 周`** | **`+1 周`** | **N7 + N8 加固**：`AirTTY Agent Protocol v1` 两层隔离 + 每 CLI 三件套（Manifest + 纯 Go stdlib `AgentAdapter` 零第三方 SDK + Golden Fixtures）+ 3 级自动降级；**M1a 新增 `Tiered Auto-Approval Policy Engine`** 提前消灭 `y/n` 守候；N3 退役 `FloatingPanelController*.swift`（491 LOC） |
| **M2 · Autopilot Lite + Worktree + 锁屏审批 + SFTP（`1.0`）** | 4 周 | 3.5 周 | 3.5 周 | **4–4.5 周** | **`+0.5 ~ +1 周`** | **`0 ~ +0.5 周`** | **N8 前移 `AirTTY Autopilot Lite`**（一句话拆并行/串行子任务 + 上游摘要/diff/测试自动交接 + 2–3 次有界自愈重试 + 统一验收摘要推 iPhone）；**N9 补齐 Tier 1 SSH `-R` 反向审批隧道**；N5 闭源 License 校验（1 vCPU / 1 GB `airtty-server`） |
| **小计 `M0–M2`（`1.0` 公开首发）** | **9–10 周** | **8–8.5 周** | **9–10 周** | **10–11.5 周** | **`+1 ~ +1.5 周`** | **`+1 ~ +1.5 周`** | 首发即交付「120Hz 原生多机 + **`Autopilot Lite` 一句话编排 + 分级自动审批** + 5-CLI 协议 v1 + 三层零强制安装连接 + 4G 锁屏审批 + BDP 续传」独立 `1.0` |
| **M3 · 原生轻量 Diff 审查 + 行级批注 + PR/CI（`1.2`）** | 3–4 周 | 2.5–3 周 | 2.5–3 周 | **2.5–3 周** | `0` | **`-0.5 ~ -1 周`** | 砍掉 Orca 只读 CLI 适配器；原生 Diff 视图无缝承接 `Autopilot` 统一验收摘要合并 Diff |
| **M4 · 可视化跨机 DAG + 热交接 + AIOps Bots（`1.5`）** | 4–5 周 | 3.5–4.5 周 | 3.5–4.5 周 | **3–3.5 周** | **`-0.5 ~ -1 周`** | **`-1 ~ -1.5 周`** | 核心 Planner / 上游交接 / 自愈重试已前移 M2；**M4 收窄聚焦**完整可视化跨机 DAG 图、长任务跨机热交接、Cron/Webhook/告警触发 AIOps Bots；N4 左栏底部默认折叠区 + 顶栏切换开关 |
| **合计 `M0–M4`（完整多机编排闭环）** | **16–19 周** | **14–16 周** | **15–17.5 周** | **15.5–18 周** | **`+0.5 周`** | **`-0.5 ~ -1 周`** | 精确核算：`2 + (4–5) + (4–4.5) + (2.5–3) + (3–3.5) = 15.5–18 周`；M2/M4 前移精确抵消，净增仅 M1a 分级自动审批与契约测试 `+0.5 周` |
| **M5 · 可选 ACP 视图 + Team（`2.0`）** | 持续迭代 | 持续迭代 | 持续迭代 | **持续迭代** | — | — | ACP 仍仅作 `AirTTY Agent Protocol v1` 背后可选底层传输，上层零耦合；**`windows/` WPF GUI 按 N11 冻结并移入 Post-M5 Backlog** |

*工期假设与缓冲说明：1 名熟悉本仓库的主程 + AI 编程辅助，实际以每阶段 Go/No-Go 门控为准。若 M1b 中 `codex` / `gemini` 实机冒烟遇 Hook 阻断缺陷需在适配器内部提前切换官方 `codex app-server` 或 `gemini --acp` 底层传输，M1b 上界可能延长 `+0.5 周`（对应 M1 `4–5.5 周`、`M0–M2` `10–12 周`、`M0–M4` `15.5–18.5 周`）；且 M1a（3 个本机已装 CLI + 分级自动审批引擎）验收后即可解除 M2 联调阻塞。*

### 7.2 分阶段详细规划（M0–M5）

#### **M0 · 底座安全、测试收口与品牌标识切换（2 周｜发布 `0.8.0` 稳定基线）**
- **核心改动**：
  - **P0 安全修复**：[daemon.go](../mesh/netd/daemon.go#L771-L773) `AllowHostPTY` 关闭补全 `ptyManager.CloseAll()`；实现 `revocations.json` 持久化与 `GrantTicket` 短 TTL 自动续签（[server.go](../mesh/server/server.go#L630)）。
  - **稳定与测试收口**：根治 [HANDOFF.md](../HANDOFF.md#L21-L43) 5 项 `netd` 竞态失败与 `SSHMonSSHMacTests` `SIGPIPE(141)`（**按 N11 锁定，Windows 实机 TUN Bypass 三场景测试不阻塞 M0/M1/M2 门控**）。
  - **一次性暂定品牌标识切换与集中常量化（D1 + D4 + N1 锁定）**：按第 8.2 节清单切换为暂定品牌 **`AirTTY`** — 显示名 `AirTTY`、Bundle ID（`com.airtty.*`）、App Group（`$(TEAM_ID).com.airtty.shared` / `group.com.airtty.ios`）、Keychain（`$(AppIdentifierPrefix)com.airtty.ios.shared`）、URL scheme（`airtty://`）、共享码前缀（`AT-XXXX-XXXX`）、`Application Support/AirTTY/`、Bonjour `_airtty-mesh._udp`、ALPN `airtty-mesh/1`、CLI/Daemon 二进制名（`airtty` / `airtty-netd` / `airtty-server`）及 `AIRTTY_*` 环境变量；**全部集中定义于 `Config/Base.xcconfig` 与 `mesh/proto/brand.go`**，确保 M2 公开前如需换名仅需低成本机械替换；移除 [MacInProcessCoreBridge.swift](../App/macOS/App/MacInProcessCoreBridge.swift#L36-L39) 旧路径迁移代码（`migrateLegacyMeshStateIfNeeded`）。
  - **去重与存储骨架**：在 `SSHMonCore` 合并重复的 `TerminalSnippetStore`（移除 `MobileSnippetVault`）与共享 `TerminalScreenActivityProbe`（移除 `MobileAICLIActivityDetector` 并修复 5 项缺陷）；在 `SSHMonPersistence` 新建 `WorkspaceStore.sqlite`（零旧数据迁移代码）；保留并重命名仍在活跃使用的 `WatchCatalog.swift` → **`HostSnapshotCatalog.swift`**（详见第 8.4 节）。
  - **仓库瘦身与脱敏（N2 锁定方案 A）**：先打 **`archive/pre-vnext-legacy`** git tag，随后彻底删除 `channel-core/`（14,837 LOC）、`watch-agent/`（418 LOC）、`experiments/`（17 文件）、`assets/watch/`（**2.74 MiB**），并将本地 `.gitignore` 嵌套仓 `sshmon-windows/`（`src/` 6,114 LOC / 含测试 6,295 LOC）移出工作树；清理根目录 21 份文档至 `docs/archive/`（`ORCA-INTEGRATION-PLAN.md` 标为废弃归档）；脱敏 `IOS-WATCH-REDESIGN.md` 及 8 个已跟踪测试/部署文件中的 `139.224/16` 公网 IP（含 `WINDOWS-TUN-BYPASS-REVIEW.md`）；更新 `mesh/CONTRACT.md`、清理 `mesh/go.mod` 残留驱动。
- **工程门禁注意项**：扩展 [check-apple-standards.sh](../scripts/check-apple-standards.sh#L65-L132) 补齐 4 个盲区 — 纳入 `App/iOS/Resources/Localizable.xcstrings` 检查、全仓 `@Observable` 纯度扫描、iOS View 与 `CommandPalette` 行数告警、macOS `Localizable.xcstrings` 缺 `en` 翻译计数检查。
- **量化验收 & Go/No-Go**：`go test -race -p 1 -count=3 ./sshcore ./mobile ./netd` **100% 连续 3 轮通过**；`swift test` 零 SIGPIPE；`check-apple-standards.sh` PASS；2 项安全单测绿灯；`archive/pre-vnext-legacy` tag 已推送/核验；`com.airtty.*` / `AT-XXXX-XXXX` 干净安装通过。

#### **M1 · 独立守护进程 + 协议 v1 + 分级自动审批 + 统一工作台 + 全量 5-CLI（4–5 周｜拆 M1a + M1b｜内部 Alpha）**
- **核心改动（分两子阶段，解除未装 CLI 阻塞）**：
  - **M1a（`3–3.5 周`｜底座 + 协议 v1 + 分级自动审批 + 统一工作台 + 3 个本机已装 CLI）**：
    - `mesh/netd`：`pty_sessions.go` 升级为 `ownerUserID` Multi-Attach + `controller/observer` 写锁/Resize 仲裁 + 慢观察者背压解耦 + 2 MiB 可配置 Ring + `cwd/argv/env` + `PEER_PTY_CTRL(ListSessions)` + `PTYFrameControl(8)`/`PTYFrameDetach(9)`；双端协议版本握手（`ProtocolVersion` + `EvaluateCompat`）。
    - macOS Direct（D2 锁定主推）解除 `--watch-ppid` 与退出杀 `airtty-netd`，接入 `SMAppService.agent`（`com.airtty.netd.plist`）与短路径 `c.sock`（固定 `53B` + `≥ 100B` 降级保护）；退出/关窗默认 `detach`。
    - macOS 主工作台翻转：移除/关闭 [macOS-Info.plist](../Config/macOS-Info.plist#L25-L26) `LSUIElement`、改为固定 `.regular` + `WorkbenchWindow`（左栏 `待处理 + This Mac & 远端节点/工作区/终端树`，**M1–M3 不放 `编排与触发` 区块**；中舞台统一终端，右伴侣抽屉，默认 `monitorCollapsed = true`、`stripVisible = false`）；**N3 锁定方案 A 退役 `FloatingPanelController*.swift`（491 LOC）**，保留/合并基类 `FloatingMonitorPanel.swift`（80 LOC）；解除本机节点禁用与强制连终端即监控；实现统一 **`⌘T` 启动面板**；保留 `⌘K` 清屏。
    - **落地自研主干协议 `AirTTY Agent Protocol v1` 与三件套隔离规范（N7）**：在 `mesh/proto/agent_protocol.go` 定义规范 `AgentEvent`（`session.started` / `turn.working` / `approval.requested` / `approval.resolved` / `turn.completed` / `turn.failed`）与 `ApprovalEnvelope`（零厂商字段泄漏）；实现 **3 级自动降级链**（L1 官方阻塞 API → L2 官方只读事件 → L3 共享屏幕探针）；每 CLI 配备 **声明式 Manifest + 纯 Go stdlib 薄 `AgentAdapter`（零第三方 SDK / 严禁 `@opencode-ai/plugin`）+ Golden Fixtures 契约测试** + 静态 `airtty hook-bridge` command shim。首批 **3 个本机已装 Tier-1 CLI**：
      1. **Claude Code（`2.1.337`）**：`PermissionRequest` 官方 HTTP 首选 + `PreToolUse`（exit `2`），`claude --settings <tmp.json>` 零落盘隔离，`ExitPlanMode` `updatedInput` 在适配器内消化；
      2. **OpenCode（`1.18.15`）**：`opencode --port <p> --hostname 127.0.0.1` + `OPENCODE_SERVER_PASSWORD` + 官方 SSE `GET /global/event`（`permission.asked`）+ `POST /permission/:requestID/reply`（严禁 `@opencode-ai/plugin`）；
      3. **Antigravity CLI（`agy 1.5.25`）**：`.agents/plugins/airtty/{plugin.json,hooks.json}` + `.git/info/exclude` 零侵入插件隔离、`PreToolUse` camelCase `protojson`（显式配置延长超时并实测上限；禁用 `--dangerously-skip-permissions`）+ `Stop` 回合事件。
    - **新增 `Tiered Auto-Approval Policy Engine`（分级自动审批策略引擎，N8，`+0.5 周` 核心增量）**：支持内置安全默认规则 + 工作区级 `airtty.yaml` `autoApproval` 规则加载（SHA-256 `TrustedConfigHash` 信任校验）；Tier A（只读/搜索/Worktree/格式化/单测/白名单构建）静默自动放行并记 `ApprovalLog`；Tier C 高危（`git push`/破坏性 `rm`/部署发布/密钥生产配置）硬编码强制升级人工审批；配套 `airtty policy list|check` CLI 与终端底部 `自动批: N` 静默审计计数 — **在 M1 即彻底消灭本机连续点 20 次 `y/n` 守候**。
    - 同一终端窗格内实现**渐进增强状态胶囊与内联审批条**。
  - **M1b（`1–1.5 周`｜安装并补齐剩余 2 个 Tier-1 CLI，可与 M2 前期并行）**：
    - **④ Codex CLI（`codex`）**：安装最新版并完成第 9.2 节冒烟测试；编写 `adapters/codex/`（Manifest + 纯 Go stdlib `AgentAdapter` + Golden Fixtures），接入 `.codex/hooks.json`（`PermissionRequest` / `PreToolUse` via `airtty hook-bridge`）+ `/hooks` trust verification hash 首次引导（规避已退役 `approval_policy = "untrusted"`）；若 Hook 存在阻断缺陷则在适配器内部切换官方 `codex app-server` JSON-RPC 底层传输。
    - **⑤ Gemini CLI（`gemini`）**：安装最新版并完成冒烟测试；编写 `adapters/gemini/`（Manifest + 纯 Go stdlib `AgentAdapter` + Golden Fixtures），接入 `BeforeTool`（⚠️ `timeoutUnit: ms` / `600000`！）+ `GEMINI_CLI_SYSTEM_SETTINGS_PATH` 环境变量隔离（不写 `.gemini/settings.local.json`）+ `default` 模式二次确认处理（实测 `yolo`/Policy 配合；备选官方内置 `gemini --acp` 底层传输）。
    - 补齐 5-CLI Golden Fixtures 契约测试与 3 级自动降级回归套件。
- **工程门禁注意项**：**严禁向贴顶文件直接追加代码！** 改造前必须拆出独立 extension/helper 文件：[SSHTerminalSession.swift](../App/macOS/Terminal/Session/SSHTerminalSession.swift)（496/500）、[SSHTerminalSession+OutputAndActivity.swift](../App/macOS/Terminal/Session/SSHTerminalSession+OutputAndActivity.swift)（493/500）、[MobileTerminalSessionController.swift](../App/iOS/MobileTerminalSessionController.swift)（493/500）、[SSHJumpChannelEditorSheet.swift](../App/macOS/Settings/JumpChannels/SSHJumpChannelEditorSheet.swift)（350/350）。保持 Swift 6.0 strict concurrency（零新增 `@unchecked Sendable` 泛滥）。`mesh/netd/adapters/` 静态检查零第三方 wrapper SDK 依赖。
- **量化验收 & Go/No-Go**：强杀 macOS GUI App（`kill -9`）后，本机与远端正在跑的终端 / Agent 会话 **100% 存活**，重启后 `< 1.5s` 接回并完整回放最近 2 MiB 输出；Mac + iPhone 同时挂载同一 PTY 时，弱网（200ms RTT / 5% 丢包）手机观察者导致主控端输入延迟增幅 `< 10ms`；**M1a 门禁**：`claude` / `opencode` / `agy` 阻塞审批 `allow`/`deny`/5min 超时默认拒绝 100% 闭环且用户全局配置零改动；**分级自动审批门禁**：常规只读/格式化/单测 **100%** 静默放行并写 `ApprovalLog`，Tier C 高危命令 **100%** 阻断升级；**M1b 门禁**：`codex` / `gemini` 同等闭环 + 5-CLI Golden Fixtures CI 全绿 + 模拟上游 schema 破坏自动降级至 L2/L3 不瘫痪终端。

#### **M2 · `Autopilot Lite` + 并行 Worktree + 手机免公网审批 + 三层连接闭环（4–4.5 周｜`1.0` 公开首发 & Pro 试收费）**
- **核心改动**：
  - **前移交付 `AirTTY Autopilot Lite`（N8，`+0.5 ~ +1 周` 核心增量）**：
    - 一句话自然语言目标入口（顶栏 / `⌘T` / iPhone 语音与文本 / `airtty autopilot "<goal>"`），支持简单任务直跑与多模块 **1 张紧凑计划卡**（自动拆分并行/串行子任务 + 推荐落点 + 1 键启动 / 可选 `autoStartMulti` 免守候启动）。
    - `airtty-netd` 自动创建分支与 Worktree、拉起本地或远端节点终端/Agent，**自动把上游子任务结论摘要 + diff 指针 + 测试输出注入下游 Worker**（零手动复制粘贴）。
    - **有界自愈重试循环**：单测/构建失败自动回传日志重试 **2–3 次**（配 `maxRetries` 与时长熔断），耗尽才升级打断用户。
    - 输出 **1 份统一验收摘要**（最终结论 + 测试状态 + 自愈次数 + 合并 Diff 概览 + 自动审批审计计数），支持 **1 键合并 / 开 PR** 并通过 `AUTOPILOT_SUMMARY` APNs 推送 iPhone；单终端窗格保留为随时可钻入的逃生舱。
  - **Worktree 管理器 & 同题竞赛**：`This Mac` APFS `clonefile(2)` + 远端 `git worktree`、完整自有 **`airtty.yaml`**（含 `autoApproval` / `autopilot` 与 SHA-256 首次信任确认 + 高危通配符标红）、Sleep/Close 生命周期、脏目录硬保护；保留轻量同题 Fan-out 竞赛（2–4 分屏 Power-User 模式）。
  - **补齐 Tier 1 零安装 SSH `-R` 反向审批隧道（N9）**：Mac 在线直连零安装裸 `sshd` 主机时，通过 SSH `-R`（`tcpip-forward` / `streamlocal`）将远端 Hook 请求回传本机 `airtty-netd` 执行分级自动审批与阻塞裁决（无转发权限时自动降级 L3 屏幕探针），与 Tier 2 局域网 `SMLD` 零服务端发现、Tier 3 跨网单文件静态 Go `airtty-netd` 形成完整三层连接体验。
  - `WorkspaceFileProvider`（本机 FS + SSH SFTP + Mesh `PEER_SFTP`），解除 `sftpSessions[hostID]` 单例按 `workspaceID` / `sessionID` 锚定；补齐 **SFTP 上传断点续传**（`.airtty-up-<sha6>`）；修复 MAS staging 临时目录与 Direct `startMeshDirectPortForward`。
  - `mesh/server` 新增 `workspaces` / `session_events` / `approvals` / `node_inbox_commands` / `notification_outbox` + SQLite 读写连接池分离；`APNsNotifier` 支持 **`AI_APPROVAL`** / **`AI_APPROVAL_HIGH_RISK`** / **`AUTOPILOT_SUMMARY`** 三分类可操作推送、`collapse-id` 与 `liveactivity` Push。
  - **闭源自托管打包与 License 校验（N5 + N9）**：为 `airtty-server`（单文件 Go，**1 vCPU / 1 GB RAM** 即可运行）/ `airtty-netd`（静态单文件 Go，零 Node/Python/Docker 依赖）构建签名预编译二进制与 Docker 镜像，集成 Ed25519 离线/在线 License Key 校验（Free 个人自托管 ≤ 5 节点；Team 商业授权），随包附带完整 `THIRD_PARTY_NOTICES.md`；**公开前完成 `AirTTY` 品牌/域名/商标最终复核**。
  - iPhone 主导航切为极简 4-Tab **`待处理 / 终端 / 节点 / 设置`**（+ iOS 26 `.search`）；持久化 `ptySessionID`；锁屏一键允许/拒绝/快捷回复（Ed25519 签名，高危禁止锁屏直批）+ 接收 `Autopilot` 统一验收摘要；Live Activity 升级 **`pushType: .token`**；底部微条升级为嵌入遥测条；边缘把手升级为低噪音双态审批胶囊（默认隐藏）。
  - `airtty` CLI v1（`hook-bridge / policy / autopilot / node / term / ws / sftp / skills get cli`，全 `--json`，统一 `--on <node|auto>`）。
  - `TerminalSnippetStore` 经 Mesh 实现真正跨端同步。
- **工程门禁注意项**：同步补齐 macOS 缺失的 187 条 `en` 本地化 key（总 2,273 key），并将 iOS 新增/核心 UI 全部纳入 `App/iOS/Resources/Localizable.xcstrings`（双语 `zh-Hans`/`en`，基线 73 key）。
- **量化验收 & Go/No-Go**：**5 大 Tier-1 CLI** 在 4G 蜂窝网下锁屏审批端到端延迟 P95 `< 3s`（在线节点），OpenCode Mac/iPhone 审批弹窗双向即时消除；高危命令推送 `AI_APPROVAL_HIGH_RISK` 零锁屏 `APPROVE_ONCE` 按钮；审批超时 5 分钟 **100% 默认拒绝**且迟到请求返回 `409`；**`Autopilot Lite` 端到端验收**：3 子任务（含并行 + 串行依赖 + 1 次故意注入单测失败触发自愈重试）全程零手动复制粘贴跑通并推送 1 份统一验收摘要至 iPhone；**Tier 1 零安装 SSH `-R` 审批隧道**在裸 `sshd` 主机实测闭环；100 MB 文件远程上传中途断网重连后从断点续传成功率 `100%`、吞吐 `≥ 20 MB/s`（千兆内网 / `≥ 200 Mbps` 专线）；`airtty-server` 在 `1 vCPU / 1 GB RAM` 容器压测稳定；自托管签名 Docker/二进制通过 License 节点上限单测。

#### **M3 · 原生轻量 Diff 审查 + 行级批注 + PR/CI 交付（2.5–3 周｜`1.2`）**
- **核心改动**：
  - 原生 Swift 虚拟化 Diff 视图（`This Mac` + 远端 SSH/`airtty-netd` 统一 git diff，支持统一/分栏、语法着色、大文件折叠，零 WebView/Monaco；无缝对接 `Autopilot` 统一验收摘要的合并 Diff）。
  - 行级批注卡片（持久化 `WorkspaceStore.sqlite`）+ 批量 `Send notes to agent` 回传当前终端 + **`airtty diff summary|comments|reply --json` CLI 子命令**；iPad 补齐 `.diffAndTerminal` / `.sftpAndTerminal` 分屏。
  - 轻量 Source Control（stage / commit / push / 一键开 PR via `gh` 或 GitHub API）+ 可见性感知自适应退避 `ChecksPanel`（CI 失败一键发回终端会话修复）。
  - 轻量配额/上下文余量显示（仅官方公开 CLI/Hook 字段，不引入脆弱爬虫）。
- **量化验收 & Go/No-Go**：渲染 2,000 行 / 50 文件 Diff 帧率稳定 `≥ 60fps`、内存增量 `< 80 MiB`；行级批注打包回传后 Agent 准确命中行号定位。

#### **M4 · 可视化跨机 DAG 编排 + 长任务热交接 + 定时/告警 AIOps Bots（3–3.5 周｜`1.5`）**
- **核心改动（因核心 Planner / 摘要交接 / 自愈重试已前移 M2，M4 精简聚焦 `-0.5 ~ -1 周`）**：
  - **完整可视化跨机 DAG 编排图**：在 M2 `Run / Dispatch` 底座上扩展可视化依赖画布、父子 Worktree 谱系、复杂 `DecisionGate` 人工拍板门控与 `airtty` CLI v2（`run / dispatch / ask / ws handoff --on <node|auto>`、`skills get orchestration --full`）。
  - **UI 入口落位（N4 锁定：先做后调）**：在 macOS 左栏底部新增**默认折叠**的 `编排与触发` 区块，同步提供命令面板（`⇧⌘P`）/ 顶栏快捷入口与布局配置开关，便于后续按真实日用反馈无痛切换为顶栏 Popover。
  - **资源感知调度**：`NodeDispatchScore` 实时评分、硬门槛防爆盘/爆内存拦截、空闲 Worktree 自动建议 Sleep。
  - **长任务一键跨机热交接**：`This Mac` → 远端常在线 Tier 3 节点（推临时分支/patch + 摘要 + 环境提示 + 挂起本地工作区），低电量/长任务/合盖前主动提醒。
  - **定时（Cron）/ Webhook / 告警驱动 AIOps 只读排障 Bots**：双向 Webhook（出站 Slack/飞书/钉钉/通用 + 入站 GitHub/Sentry HMAC 触发器）+ 定时巡检触发 + 平面 `SOUL.md` / `MEMORY.md`；严格 `NodeSelfPolicy.AllowReadOnlyTriageAgent` 签名授权与只读命令白名单。
- **量化验收 & Go/No-Go**：5 节点跨机可视化 DAG 跑通（含 1 个手机 DecisionGate 放行）；长任务 Mac → 远端 Tier 3 节点热交接成功续跑；AIOps 排障 Agent 注入写命令/危险命令被白名单 **100% 拦截**；同一告警持续抖动 1 小时仅触发 **1 次**自动排障（冷却去重生效）。

#### **M5 · 生态深化与 Team 治理（持续迭代｜`2.0`）**
- **核心改动**：
  - **（已移入 Post-M5 Backlog｜N11 锁定）** `windows/` WPF 桌面 GUI 客户端保持原样**完整冻结**，退出活跃 M5 路线图；当前 100% 聚焦 macOS + iOS/iPadOS + Go `airtty-netd`/`airtty-server`（仅在低成本时顺手保持 `GOOS=windows` 编译检查）。待 Post-M5 视需求再启动 GUI 对齐（统一节点/工作区/终端树、多端 PTY 协议帧、脱离 `--watch-ppid`、ConPTY `AgentAdapter`）。
  - 渐进评估可选结构化只读视图与 Headless 调度后端：在 `AgentAdapter` 内部按需启用官方二进制原生内置的开放标准 **ACP（`gemini --acp` / `agy acp` / `opencode acp`）**、`codex app-server` 与 Claude `stream-json` 作为底层传输 — **始终通过 `AirTTY Agent Protocol v1` 隔离，绝不让上层核心直接耦合 ACP**，保持终端为主的一体化体验。
  - 团队版能力：RBAC 审计日志、共享码会话只读围观/协作审批、私有中继多区域集群部署包、MySQL 高可用指南。
  - 可选沙箱容器/VM 后端（Docker / Devcontainer / Apple `Virtualization.framework`）与 Slack/Linear 双工连接器。

### 7.3 可量化性能基准测试方案（对照 Electron 类 ADE）

在相同硬件（如 MacBook Pro M3 Pro 32 GB + 同网段/跨省 Linux 开发机 + iPhone 5G）上以自动化脚本实测并公示（**严禁拍脑袋编造数据，以发布前实测报告为准**）：

| 基准项 | 测试脚本 / 负载条件 | `AirTTY` 目标阈值 | 对比观测点（Electron 类 ADE 如 Orca） |
| --- | --- | --- | --- |
| **冷启动到首帧可输入** | 退出后重新打开，恢复 3 项目 / 5 会话 | `≤ 1.2s` | Electron 主进程 + 渲染进程 + Node daemon 启动耗时 |
| **5 并发 Agent 内存 RSS** | 5 个 Worktree 并行运行高输出脚本/Agent 10 分钟 | `≤ 600 MiB`（GUI + `airtty-netd` 合计，不含 Agent 本身） | Electron 全部 Helper + Renderer + Node runtime RSS |
| **10 并发 Agent 内存 RSS** | 10 个 Worktree（6 活跃 + 4 后台输出） | `≤ 1.1 GiB`（不出现 $O(n^2)$ 增长） | 对照公开 Issue `#16038` / `#15241` / `#29899` |
| **高吞吐终端帧率 & CPU** | `yes` / 编译日志 `10 MB/s` 连续刷屏 60s | macOS `≥ 90fps`（Metal 120Hz 屏），单核 CPU `< 25%` | `xterm.js` WebGL 掉帧与丢字符率 |
| **Git 子进程风暴防护** | 10 个 Worktree 同时高频写文件 5 分钟 | `git` 调用经防抖合批 `≤ 200 次/5min`，主线程最大阻塞 `< 16ms` | 对照公开 Issue `#53209`（17k+ `git.exec` / 47.5s 挂起） |
| **远程大文件上传吞吐** | 上传 500 MB tar.zst 到 60ms RTT 云主机（中途断网 1 次） | 启用 BDP 8 MiB + 续传，`≥ 15 MB/s`（带宽允许下跑满 85%+） | 对照公开 Issue `#41199`（~1 MB/s 同步上传） |
| **手机切网恢复延迟** | iPhone Wi-Fi → 5G 切换 + 退后台 60s 返回 | `ResumableStream` / PTY 续连恢复 `≤ 3s` | 对照公开 Issue `#30498`（~30s）/ `#26488` |
| **同局域网路径选择** | Mac 与 iPhone 同 Wi-Fi（关闭公网服务器） | `SMLD` + P2P **100% 走 LAN 直连**，RTT `< 5ms` | 对照公开 Issue `#56080`（LAN 仍走 Relay） |

---

## 8. 商业化、全新品牌重塑与仓库深度治理

### 8.1 定价、闭源许可策略与功能切分（BYOS 零 Token 加价｜N5 锁定）

原则：**本机全功能免费获客 + 为真实产生网络/中继/推送/团队治理价值的跨机能力收费**。

| 档位 | 目标用户 | 参考定价 | 包含能力边界 |
| --- | --- | --- | --- |
| **Free** | 个人本机开发 & 基础 SSH 终端 | **$0（永久免费）** | `This Mac` 无限项目/Worktree/并行会话、完整 120Hz 终端/6 窗格分屏/广播、Tier 1 零安装 SSH（含 `-R` 在线审批隧道 + SFTP 续传 + 外部 IDE + 端口转发）、Tier 2 局域网 `SMLD` 零服务端直连、**最多 2 台 Mesh 设备**、本地 5-CLI 适配 + **分级自动审批 + 本机 `Autopilot Lite`** & Diff 审查、基础嵌入式遥测条 |
| **Pro** | 多机重度开发者（Mac + 服务器 + iPhone/iPad） | **$8–12 / 月**（或 $79–99 / 年；早鸟买断可选） | 无限远程节点与设备、官方全球多区域 **高速 `SMUR` UDP/WSS 兜底中继**（高带宽配额）、**无限可操作 APNs 锁屏审批 + `Autopilot` 验收摘要推送 + ActivityKit 灵动岛远端 Push**、离线签名审批队列、跨端同步 Snippet/Runbook、**跨机 `Autopilot` / 可视化 DAG 编排 & 工作区一键热交接**、**定时/Webhook/告警驱动 AIOps 只读排障 Bot** |
| **Team** | 5–50 人研发 / 基础设施团队 | **$19–25 / 席位 / 月** | Pro 全部 + 团队共享节点池、细粒度协作/只读围观与审批流、集中审计日志（命令/自动审批/人工审批/文件传输留痕）、Passkey/SSO 强制策略、SLA 中继带宽、团队 MySQL 部署支持 |
| **Self-Hosted** | 隐私/合规敏感个人或企业 | **免费个人自托管版（限 5 节点，含免费 License Key）**；Team 商业 License | **闭源签名预编译单文件 Go 二进制 / 官方 Docker 镜像 + 离线/在线 License Key 分发**；极轻 `airtty-server`（**1 vCPU / 1 GB RAM** + SQLite/MySQL）+ `SMUR` 中继 + 私有 STUN；自带 APNs/Webhook 凭据，零数据经过官方服务器 |

#### 许可协议与二进制分发策略（N5 锁定：暂定不开源 / Closed-Source Proprietary）
- **全栈暂定闭源**：所有端客户端（macOS / iOS / iPadOS / Windows）、服务端 `mesh/server`（`airtty-server`）与守护进程/CLI（`airtty-netd` / `airtty`）**均为暂定闭源专有软件（Proprietary）**，不对外开源源码。
- **Self-Hosted 交付**：通过**签名/公证预编译二进制**（macOS / Linux / Windows）与**官方 Docker 镜像**发布，配合 **Ed25519 离线签名或在线激活 License Key** 校验节点/席位配额（个人免费自托管上限 5 节点；Team/企业走商业授权）。
- **未来可选弹性**：保留后续按生态需要开放**局部外围 SDK / Hook 协议规范 / CLI 工具**或评估 Source-Available 模式的可能性，但不作当前公开承诺。
- **第三方开源依赖合规**：闭源二进制分发仍严格履行上游开源许可声明义务 — 随安装包与文档附带 `THIRD_PARTY_NOTICES.md`，完整保留自定义 `SwiftTerm`（MIT，见 [LICENSE](../Packages/SwiftTerm/LICENSE)）、`mesh/go.mod` Go 模块与 `mesh/web` 前端依赖的版权与许可文本。

### 8.2 全新独立品牌重塑方案：`AirTTY`（暂定名 / Provisional，D1 + N1 锁定）

**核心策略（D1 + D4 + N1 联动）**：彻底放弃 `SSH Mon` — `Mon` 把认知锁死在监控浮窗，`SSH` 掩盖了 `This Mac` 本机优先、并行 Worktree 与 AI 编排。**现已锁定暂定品牌名 `AirTTY`（`airtty` / `AIRTTY` / 目录 6 字符 / 共享码 `AT-XXXX-XXXX`）**；趁 Clean Reboot 在 M0 一次性切换全部外部与运行时标识符，并**集中收口至 `Config/Base.xcconfig` 与 `mesh/proto/brand.go` 常量**，确保公开前若需换名仅是一次低成本机械 pass。

> [!WARNING]
> **`AirTTY` 公开撞名核查：黄灯预警（中–高邻近碰撞，2026-12-06 快查实证）**
> - **npm 精确词根 + 同赛道命中**：**`airtty-mcp` v`0.3.11`**（`https://www.npmjs.com/package/airtty-mcp`）— 开源 *"AirTTY MCP server"*，定位为让 **Claude Code** 等 AI 工具访问路由器/网络硬件串口（serial console）。虽非远程终端编排产品，但同时命中 `AirTTY` + `TTY/console` + `Claude Code`，存在未来 MCP 包命名冲突与 SEO 抢词风险。
> - **低–中度邻近词**：GitHub `mjwhitta/artty`（"Art for your TTY"）；外部品牌/拼写近似 **`Airties`**（Wi-Fi 网络厂商）、**`Alacritty`**（知名终端模拟器）、**`Arrietty`**（动画电影名，语音/搜索易误纠）；App Store 近似 `Airothy` / `AIrType` / `AirFitty`（暂未见精确同名 `AirTTY` App、PyPI 或 Homebrew 包）。
> - **未核查项**：`.dev` / `.app` / `.io` / `.com` 公开检索未见大型活跃站（⚠️ **未收录 ≠ 可注册**）；M0–M1 内部研发使用 **`AirTTY` 无硬阻塞**，**M2 公开首发前必须完成** `airtty-mcp` 活跃度、WHOIS、GitHub `airtty` org、App Store Connect 名称与 USPTO/CNIPA/EUIPO（Class 9/42）直查。若受阻，立即从下方备选短名单切换。

#### 备选品牌短名单（仅当 `AirTTY` 公开前核查受阻时启用；均 ≤ 8 字符满足 `sun_path` 安全余量）

| 候选名 | CLI / 安全短别名 | 配置文件 / URL Scheme | 候选域名（待实查） | 一句话标语（中 / 英） | 评估与商标排查重点 |
| --- | --- | --- | --- | --- | --- |
| **1. Kestrel** *(备选 A · 旗舰品牌感)* | `kestrel` / `ksl` | `kestrel.yaml` / `kestrel://`（目录 7 字符） | `kestrel.sh` / `kestrel.dev` / `getkestrel.app` | 极速原生多机终端与 AI 工作台 / *Native speed. Every machine. Zero Electron.* | **全球品牌感最强**，脱离工具词天花板；需排查 ASP.NET Core 内嵌 `Kestrel` Web Server 与 App Store 占用 |
| **2. MeshTerm** *(备选 B · 品类精准)* | `meshterm` / `mterm` | `meshterm.yaml` / `meshterm://`（目录 8 字符） | `meshterm.dev` / `meshterm.app` / `meshterm.sh` | 免公网跨机原生终端与 AI 编排 / *One native mesh terminal for local and remote agents.* | **搜索意图最精准**、零解释成本；描述性较强，需核验 USPTO/CNIPA 商标显著性 |
| **3. TermGrid** *(零割裂平衡派)* | `termgrid` / `tgrid` | `termgrid.yaml` / `termgrid://`（目录 8 字符） | `termgrid.dev` / `termgrid.app` / `termgrid.sh` | 跨机原生终端网格 / *Every terminal and agent, on one native grid.* | 天然表达多窗格分屏 + 本机/远端节点网格，完全不割裂终端与 AI |
| **4. FleetTTY** *(硬核极客派)* | `fleettty` / `ftty` | `fleettty.yaml` / `fleettty://`（目录 8 字符） | `fleettty.dev` / `fleettty.sh` | 掌管整支机器舰队的原生终端 / *One native terminal for your entire fleet.* | 对重度终端/基础设施开发者最直白；三个 `t` 连写需注意口头拼写 |
| **5. HelmGrid** *(编排意象派)* | `helmgrid` / `hgd` *(避开 Mercurial `hg`)* | `helmgrid.yaml` / `helmgrid://`（目录 8 字符） | `helmgrid.dev` / `helmgrid.app` | 掌舵每台机器的终端与 Agent / *Take the helm of every machine and agent.* | 编排感强；注意与 CNCF `Helm` 的区分度 |
| **6. Tether** *(随身续连派)* | `tether` / `tth` | `tether.yaml` / `tether://`（目录 6 字符） | `tether.sh` / `tetherterm.dev` | 随时随地系留你的 Mac 与服务器 / *Stay tethered to every terminal, anywhere.* | 强突出手机 12h 续连与随时审批；需重点排查 Tether（加密/热点）商标冲突 |

#### M0 一次性工程改名范围清单（暂定 `AirTTY`，全部集中至 `xcconfig` / Go 常量）

| 改名层级 | 标识符类别 | 基线 `71173fb` 现值与源码位置 | M0 目标值（暂定 `AirTTY`） | 是否必须 M0 切 |
| :---: | --- | --- | --- | :---: |
| **对外/运行时** | App 显示名 | `SSH Mon`（[macOS-Info.plist](../Config/macOS-Info.plist#L11-L12)、[iOS-Info.plist](../Config/iOS-Info.plist#L11-L12)） | `AirTTY` | **必须** |
| **对外/运行时** | Bundle ID 族 | `com.sshmon.{mac,mac.netd,mac.askpass,mac.widgets,ios,ios.widgets}`（[Base.xcconfig](../Config/Base.xcconfig#L17)、`Config/` [README.md](../Config/README.md#L88)；打包脚本硬编码 `codesign --identifier` 见 [build-app.sh](../scripts/build-app.sh#L207-L223) 与 [build-netd.sh](../scripts/xcode/build-netd.sh#L84) / [build-netd.sh](../scripts/xcode/build-netd.sh#L148)） | `com.airtty.*` | **必须** |
| **对外/运行时** | App Group | `$(TEAM_ID).com.sshmon.shared` / `group.com.sshmon.ios`（[Base.xcconfig](../Config/Base.xcconfig#L28-L29)、[Local.xcconfig.example](../Config/Local.xcconfig.example#L5)、[iOS.entitlements](../Config/iOS.entitlements#L5-L8)、[iOSWidget.entitlements](../Config/iOSWidget.entitlements#L5-L8)） | `$(TEAM_ID).com.airtty.shared` / `group.com.airtty.ios`（`group.com.airtty.*`） | **必须** |
| **对外/运行时** | Keychain Service / Access Group | Service：`local.sshmon.ssh.credentials`（[CredentialsStore.swift](../Packages/SSHMonKit/Sources/SSHMonSSHMac/Credentials/CredentialsStore.swift#L18)）、`com.sshmon.ios.secrets`（[MobileKeychainStore.swift](../App/iOS/MobileKeychainStore.swift#L7)）；Access Group：`$(AppIdentifierPrefix)com.sshmon.ios.shared`（[iOS.entitlements](../Config/iOS.entitlements#L11)、[iOSWidget.entitlements](../Config/iOSWidget.entitlements#L11)、硬编码覆写生成器 [sync-signing-config.py](../scripts/sync-signing-config.py#L269-L270)） | `com.airtty.mac.credentials` / `com.airtty.ios.secrets` / `$(AppIdentifierPrefix)com.airtty.ios.shared` | **必须** |
| **对外/运行时** | URL Scheme | `sshmon://`（[macOS-Info.plist](../Config/macOS-Info.plist#L43-L46)、[iOS-Info.plist](../Config/iOS-Info.plist#L59-L62)、[WidgetSnapshots.swift](../Packages/SSHMonKit/Sources/SSHMonShared/WidgetSnapshots.swift#L28-L34)） | `airtty://` | **必须** |
| **对外/运行时** | 共享码前缀 | `SM-XXXX-XXXX`（[crypto.go](../mesh/server/crypto.go#L144-L160)、[models.go](../mesh/proto/models.go#L507-L508)、[MeshShareModels.swift](../Packages/SSHMonKit/Sources/SSHMonCore/Mesh/MeshShareModels.swift#L311-L313) 及 Web/WPF 校验） | `AT-XXXX-XXXX` *(引用 `71173fb` 既有协议时保留字面 `SM-XXXX-XXXX`)* | **必须** |
| **对外/运行时** | 数据目录 & Socket | `Application Support/SSHMon/`（[MacInProcessCoreBridge.swift](../App/macOS/App/MacInProcessCoreBridge.swift#L18-L33)）、`/tmp/sm-mesh-<uid>/control.sock` | `Application Support/AirTTY/` & `.../run/c.sock`（固定 `53B`，用户名余量 **`50B`**，`sun_path` 上限 `104B` 含 NUL） | **必须** |
| **对外/运行时** | CLI / Daemon / Plist | `sshmon-netd`、`sshmon-server`、`SSHMonAskpass` | `airtty`、`airtty-netd`、`airtty-server`、`com.airtty.netd.plist` | **必须** |
| **网络协议** | Bonjour & QUIC ALPN | `_sshmon-mesh._udp`（[macOS-Info.plist](../Config/macOS-Info.plist#L37)、运行时常量 [LocalNetworkPermissionService.swift](../App/macOS/Mesh/LocalNetworkPermissionService.swift#L20)、注释 [lan_discovery.go](../mesh/netd/lan_discovery.go#L20)）、`sshmon-mesh/1`（[tls_identity.go](../mesh/netd/tls_identity.go#L17)） | `_airtty-mesh._udp`、`airtty-mesh/1` | **必须** |
| **配置/环境** | 配置文件 / 环境变量 / 临时文件 | `SSHMON_*`、`.sshmon-part-*` | `airtty.yaml`、`AIRTTY_*`、`.airtty-part-*` / `.airtty-up-*` | **必须** |
| **纯内部源码** | SwiftPM 模块 / Go module / `.xcodeproj` | `SSHMonKit` / `SSHMonCore` / `sshmon/mesh` / `SSHMon.xcodeproj` | `AirTTYKit` / `airtty/mesh`（可选独立机械 PR） | **可选延后** *(不暴露给用户，避免 M0 制造巨型 git diff 噪音)* |

### 8.3 仓库根目录 21 份历史文档（共 4,755 行）治理清单

*（除已落仓的权威总规划 `docs/AIRTTY-MASTER-PLAN.md` 外，本轮未改动任何根目录历史文档；以下 21 份文档治理清单在 M0 第一批 PR 中一次性执行）*

| 处置 | 文件 | 行数 | 处理动作与原因 |
| --- | --- | ---: | --- |
| **保留并重写** | [README.md](../README.md) | 199 | 重写为 `AirTTY` 新定位（`0.8.0+`），删除停留在 `0.6.0–0.6.1` 的过期段落（`L16` 旧 Phase 6 状态表行、`L187` `0.6.0` 标题、`L199` 声称“未实现 P2P/多跳”） |
| **已落仓 / 取代** | `docs/AIRTTY-MASTER-PLAN.md`（M0 可选根 `ROADMAP.md` 索引） | — | 仓库唯一权威产品与技术总纲（由本文同步落仓） |
| **保留（临时）** | [HANDOFF.md](../HANDOFF.md) | 112 | 清空 5 项 `netd` 竞态与 `SIGPIPE` 验收后迁入 `docs/archive/` |
| **归档（已取代）** | [SSHMON-MASTER-PLAN.md](archive/planning/SSHMON-MASTER-PLAN.md) | 450 | 移至 `docs/archive/planning/`，顶部加 `SUPERSEDED by docs/AIRTTY-MASTER-PLAN.md` 横幅 |
| **归档（已取代）** | [SSHMON-ROADMAP.html](archive/planning/SSHMON-ROADMAP.html) | 499 | 同上 |
| **归档（已废弃）** | [ORCA-INTEGRATION-PLAN.md](archive/planning/ORCA-INTEGRATION-PLAN.md) | 170 | **严格标记 `DEPRECATED / ARCHIVED`**：D5 已锁定独立产品路线、不做 Orca 集成，不再作为活跃依赖，移至 `docs/archive/planning/` |
| **归档（已过时）** | [PRODUCT.md](archive/legacy-0.6/PRODUCT.md) | 127 | 移至 `docs/archive/legacy-0.6/`，修复/标注 `L126` 断链 `WATCH.md` |
| **归档（已过时）** | [PLAN.md](archive/legacy-0.6/PLAN.md) | 281 | 移至 `docs/archive/legacy-0.6/` |
| **归档（已过时）** | [DESIGN.md](archive/legacy-0.6/DESIGN.md) | 165 | 移至 `docs/archive/legacy-0.6/`（旧 `252×40` 胶囊已删） |
| **归档（已过时）** | [CAPSULE-DESIGN.md](archive/legacy-0.6/CAPSULE-DESIGN.md) | 24 | 移至 `docs/archive/legacy-0.6/` |
| **归档（已过时）** | [MACOS-OPTIMIZATION.md](archive/legacy-0.6/MACOS-OPTIMIZATION.md) | 205 | 移至 `docs/archive/legacy-0.6/` |
| **归档（已过时）** | [VERIFICATION.md](archive/legacy-0.6/VERIFICATION.md) | 360 | 移至 `docs/archive/legacy-0.6/`（有效验收项并入 `docs/testing.md`） |
| **脱敏后归档** | [IOS-WATCH-REDESIGN.md](archive/ios-watch/IOS-WATCH-REDESIGN.md) | 346 | **先脱敏 `L35, L73` 明文公网 IP**，再移至 `docs/archive/ios-watch/` |
| **归档（Watch 已删）** | [IOS-WATCH-PROTOTYPE.html](archive/ios-watch/IOS-WATCH-PROTOTYPE.html) | 332 | 移至 `docs/archive/ios-watch/` |
| **归档（Watch 已删）** | [IOS-WATCH-EXECUTION.md](archive/ios-watch/IOS-WATCH-EXECUTION.md) | 274 | 移至 `docs/archive/ios-watch/` |
| **归档（Watch 已删）** | [IOS-WATCH-REPORT.md](archive/ios-watch/IOS-WATCH-REPORT.md) | 161 | 移至 `docs/archive/ios-watch/` |
| **归档（Watch 已删）** | [IOS-WATCH-REDESIGN-REPORT.md](archive/ios-watch/IOS-WATCH-REDESIGN-REPORT.md) | 139 | 移至 `docs/archive/ios-watch/` |
| **归档（Watch 已删）** | [IOS-WATCH-EXECUTION-REPORT.md](archive/ios-watch/IOS-WATCH-EXECUTION-REPORT.md) | 136 | 移至 `docs/archive/ios-watch/` |
| **归档（Watch 已删）** | [IOS-WATCH-OPTIMIZATION.md](archive/ios-watch/IOS-WATCH-OPTIMIZATION.md) | 114 | 移至 `docs/archive/ios-watch/` |
| **脱敏后归档（已修复）** | [WINDOWS-TUN-BYPASS-REVIEW.md](archive/reviews/WINDOWS-TUN-BYPASS-REVIEW.md) | 290 | **归档前同步脱敏（见 5.7 节）**；顶部标注「R1+R2 已于 `71173fb` 前合入，待实机三场景勾选」，移至 `docs/archive/reviews/` |
| **归档（专题笔记）** | [claude-local-identity.md](../claude-local-identity.md) | 363 | 移至 `docs/notes/` 或 `docs/archive/` |
| **直接删除** | [Untitled.rtf](../Untitled.rtf) | 8 | 无用草稿，删除 |

*清理后根目录仅保留 `README.md` 与可选 `ROADMAP.md` 索引（权威全文位于 `docs/AIRTTY-MASTER-PLAN.md`，另留临时 `HANDOFF.md`），文档噪音从 21 份（4,755 行）压降至 2–3 份。*

### 8.4 遗留代码目录与窗口体系清理清单（N2 + N3 已全部锁定方案 A）

趁 Clean Reboot 一次性清理历史实验目录与死代码（**均已锁定执行**，合计移除主仓 `15,255 LOC` 死 Go/Python 代码、`2.74 MiB` Watch 历史图片、本地 `6,295 LOC` 重复 Windows 副本及 `491 LOC` 悬浮窗控制器）：

| 目录 / 文件 | 实测规模 | 现状与引用关系 | 已锁定 M0/M1 处置 |
| --- | --- | --- | --- |
| `watch-agent/`（原 `watch-agent/README.md`，见 tag `archive/pre-vnext-legacy`） | 3 文件 / 418 LOC（`sshmon_agent.py` 258L、`test_agent.py` 107L、`README.md` 53L） | 专为已删除的 Apple Watch 直连 HTTPS `/v1/snapshots` 编写的 Python `/proc` 采集脚本 | **M0 已锁定（N2）**：打 `archive/pre-vnext-legacy` tag 后删除 |
| `assets/watch/` | 2 张 PNG（**2.74 MiB** / `2,869,795` B：`approved-instrument-a.png`、`reference-flow-b.png`） | Apple Watch 历史视觉稿 | **M0 已锁定（N2）**：打 tag 后直接删除，减小仓库体积 |
| [WatchCatalog.swift](../Packages/SSHMonKit/Sources/SSHMonShared/WatchCatalog.swift) & [WatchTransportTests.swift](../Packages/SSHMonKit/Tests/SSHMonSharedTests/WatchTransportTests.swift) | 130 + 376 = 506 LOC | ⚠️ **切勿误删！** `WatchCatalog` 仍被 [MobileAppGroupCache.swift](../App/Shared/iOS/MobileAppGroupCache.swift#L35-L45)、[MobileServerAPIClient.swift](../App/iOS/MobileServerAPIClient.swift#L251) 与 [MobileAppModel.swift](../App/iOS/MobileAppModel.swift#L127) 用于 iOS App Group Widget 快照缓存 | **M0 已锁定（N2）**：**保留逻辑，重命名为 `HostSnapshotCatalog.swift`**，并对 [WatchTransportTests.swift](../Packages/SSHMonKit/Tests/SSHMonSharedTests/WatchTransportTests.swift) 脱敏 IP |
| `channel-core/`（原 `channel-core/README.md`，见 tag `archive/pre-vnext-legacy`） | **14,837 LOC** Go | Cisco IPSec IKEv1 实验原型；自述“暂停此 Go 实验路线，不属于 Swift Package 或 Xcode 应用目标，也未接入” | **M0 已锁定（N2）**：打 `archive/pre-vnext-legacy` tag 后删除 |
| `experiments/`（原 `experiments/SSHNetworkChannels/README.md`，见 tag `archive/pre-vnext-legacy`） | 17 文件（`AppleVPNProbe/`、`SSHNetworkChannels/`） | 早期 VPN/通道调研原型，已被 `mesh/` QUIC + `sshcore` 取代 | **M0 已锁定（N2）**：打 `archive/pre-vnext-legacy` tag 后删除 |
| `sshmon-windows/` | `src/` 非测试 6,114 LOC（20 `.cs`）；含 `tests/` 共 6,295 LOC（21 `.cs`，`.gitignore` 嵌套 `.git` 仓） | 早期 M1 监控坞；与主仓 `windows/`（45,849 LOC 非测试 / 48,303 含测试）并存极易改错 | **M0 已锁定（N2）**：移出工作树至仓库外本地归档 |
| `FloatingPanelController*.swift`（vs 基类 [FloatingMonitorPanel.swift](../App/macOS/MonitorPanels/Panels/FloatingMonitorPanel.swift)） | 可直删控制器 **491 LOC**（294 + 197）；基类 **80 LOC**（含 `MultiHostStripController*.swift` 711 LOC 共 **1,282 LOC**） | 独立每主机悬浮监控窗（[FloatingPanelController.swift](../App/macOS/MonitorPanels/Panels/FloatingPanelController.swift#L6-L20)），与主工作台及边缘把手三套窗口重叠；⚠️ **[DockPanel.swift](../App/macOS/MonitorPanels/Panels/DockPanel.swift#L4) 继承 `FloatingMonitorPanel`** 并驱动边缘胶囊（`MultiHostStripController` `#L8-L9`） | **M1 已锁定（N3）**：删除 `FloatingPanelController*.swift`（**491 LOC**）；**保留或合并 `FloatingMonitorPanel.swift`（80 LOC）** 供 `DockPanel` 继承，仅留 `WorkbenchWindow` + 1 个可选 `28×76 pt` 边缘审批胶囊 |

---

## 9. 核心风险、未验证项与决策清单

### 9.1 风险矩阵

| 风险 | 概率 | 影响 | 缓解策略 |
| --- | :---: | :---: | --- |
| **官方 Agent 自带远程遥控挤压**（实证：`claude 2.1.337` 已内置 `--remote-control` / `--bg`，`agy 1.5.25` 已内置 `agy remote-control`） | 高 | 高 | 官方只会服务单一自家模型且绑定云端；**AirTTY** 站位 **跨 5 大 CLI 统一控制面 + 120Hz 统一日常原生终端 + 自有裸机/GPU/内网多机 + 原生 SSH/SFTP/端口转发 + 零知识 P2P Mesh**（即使不跑 AI 也是顶级终端） |
| **5 大 Agent CLI Hook/协议高频变更** | 高 | 中 | **N7 两层严格隔离**：上层只认自研 `AirTTY Agent Protocol v1`；每 CLI 独立目录含声明式 Manifest + 纯 Go stdlib 薄 `AgentAdapter`（零第三方 wrapper SDK / 禁止 `@opencode-ai/plugin`）+ **Golden Fixtures 契约测试**（改版只修单文件）；内置 **3 级自动降级**（L1 官方阻塞 API → L2 官方只读事件 → L3 屏幕探针），永不弄瘫 PTY 终端 |
| **远程审批 / 分级自动审批误放行与安全责任** | 中 | 极高 | 默认 Approve-first + 硬编码不可绕过的 **Tier C 高危红线**（`git push`/破坏性 `rm`/部署发布/密钥生产配置/超预算，推 `AI_APPROVAL_HIGH_RISK` 锁屏无 `APPROVE_ONCE`）；仓库 `airtty.yaml` 的 `autoApproval.allow` 变更必须经 SHA-256 `TrustedConfigHash` 确认（高危通配符标红）；超时 5min 主动显式拒绝（早于 CLI fail-open）；Ed25519 私钥签名 + 完整 `ApprovalLog`（含 `auto_policy` 规则 ID） |
| **`Autopilot` 自愈重试失控（死循环烧 Token）** | 中 | 中 | **N8 有界重试与熔断**：单子任务默认 `maxRetries = 2–3` 次、单 Run 默认 `maxRunMinutes = 45` 分钟与可选预算上限；连续相同错误指纹提前终止重试并转人工 `DecisionGate` 通知 |
| **官方中继带宽滥用与合规成本** | 中 | 高 | 已有 P2P CGNAT 优先打洞（绝大部分流量不走中继）+ 每用户无锁 GCRA 令牌桶（`SMUR`）与 `DefaultRelayKbpsCap`（[models.go](../mesh/server/models.go#L351)）；Free 档限低速兜底中继，Pro/Team 按档位配额 |
| **单人/小团队战线过长（多端+后端+5 CLI）** | 高 | 高 | 严格顺序执行 M0–M5 门控，M1 拆 **M1a（3 个已装 CLI）+ M1b（2 个待装 CLI）** 隔离风险；**按 N11 100% 聚焦 macOS Direct + iOS/iPadOS + Go `netd`/server**，`windows/` WPF GUI 保持完整冻结并移入 Post-M5 Backlog（不以 Windows 实机测试阻塞 M0/M1/M2）；已砍掉 Orca 集成与老版本兼容分支；坚决拒绝 Monaco / Chromium / 插件市场 / Watch |
| **热点文件贴顶与 Swift 6 / 测试负债** | 中 | 中 | M0 先清 `HANDOFF.md` 竞态与 `SIGPIPE`；M1 前对 490+ 行热点文件做纯机械拆分；用 `check-apple-standards.sh` 自动卡控新代码 |
| **暂定品牌 `AirTTY` 撞名与 `sun_path` 上限** | 中 | 中 | 公开快查发现 npm 邻近包 **`airtty-mcp` v0.3.11**（黄灯）；M0 将全部标识符集中至 `xcconfig` / Go 常量，M2 公开前完成 WHOIS/App Store/商标核查，受阻即可低成本切换备选短名单；`AirTTY` 仅 `6B`（固定 `53B`，用户名余量 `50B`）且含 `< 100B` 自动路径降级 |
| **国际化本地化缺口（面向海外市场）** | 高 | 中 | 现网 macOS 缺 187 条 `en`、iOS 仅 73 个 key；M2 公开首发前将双语覆盖率作为硬门禁（`en` 缺失 = 0） |

### 9.2 显式未验证项清单（严禁当作既定事实）

*（因已取消全部 Orca 集成，原涉及 `orca-plugin.json` `capabilities`、`orca-host.d.ts`、`orca` CLI 子命令 JSON Schema 等集成类未验证项已删除；以下保留竞品基准 caveat、仓库内部实机项、**5 大 CLI 精确冒烟项**与 `AirTTY` 品牌终验项。）*

**外部竞品基准说明（仅作 1.4 / 2.1 节引用边界，因沙箱无外网未直连 GitHub API）**：
1. `stablyai/orca` 当日精确实时 Stars / Forks / Contributors 数值与单一最新 Release tag（仅从 2026-12 公开检索核实区间 `~157k–159k` stars、`v1.4.277–v1.4.280`）。
2. 官方 hosted Orca Relay 是否有免费流量/连接数上限或未公开的企业定价表（再次强调：`aiorca.dev` 为无关 Godot 插件）。
3. 除 `#16038` 经公开检索核实已通过有界 git 子进程调度器修复（本文保留作历史实证）外，其余引用的公开 Issue（`#53209`、`#56513`、`#56080`、`#41199`、`#56030`、`#56517`、`#39010`、`#55994` 等）在最新 commit 上的实时 Open/Closed 状态未通过 API 核验。
4. `#5385` 之后 `stablyai/orca` 最新 stable 是否已取消默认 YOLO 行为。

**本仓库内部待实机验证项**：
5. `HANDOFF.md` 中 5 项 `netd` 全量竞态失败与 `SSHMonSSHMacTests` `SIGPIPE(141)` 的精确根因。
6. `WINDOWS-TUN-BYPASS-REVIEW.md` 已合入代码在 Windows 实机三场景（PPPoE / Clash TUN / sing-box `strict_route: true`）的真实表现。
7. `SMAppService.agent` 在 macOS 15/26 Developer ID 公证包中的用户授权 UX 与开机自启稳定性。
8. Apple ActivityKit 远端推送（`pushType: .token`）在 4G 弱网及 iOS 低电量模式下的实际送达率与节流预算。

**5 大 Agent CLI 待 M1 实机冒烟验证项（来源：2026-12-06 5-CLI 协议核查记录）**：
9. **Claude Code（`claude 2.1.337`，M1a）**：① `Notification` 与 `Stop` 是否均支持 `type: "http"`；② `PermissionRequest` HTTP `2xx` 响应体边界、`updatedPermissions` 精确字段与 `ExitPlanMode` `updatedInput` 透传；③ 手机挂起期间用户在 Mac TUI 直接按键确认（或 HTTP 回退）的竞态渲染表现；④ `--settings <tmp.json>` 与用户全局 `~/.claude/settings.json` / `.claude/settings.local.json` 中 `hooks` 是**合并还是覆盖**。
10. **Antigravity CLI（`agy 1.5.25`，M1a）**：① `PreToolUse` 配置 `timeout: 600`（相对默认 `30s`）**是否存在硬上限**；② 超时、非零退出码（`1` vs `2`）及空 stdout `{}` 是 fail-closed、fail-open 还是回退 `ask`；③ `"decision": "allow"` 是否跳过本地弹窗，以及 `--mode auto` / `--dangerously-skip-permissions` 下 `PreToolUse` 是否仍触发；④ `--settings` 是否支持声明 hooks/plugins（若支持可进一步零落盘）；⑤ 精准工具名清单以配置低噪音 `matcher`。
11. **OpenCode（`opencode 1.18.15`，M1a）**：① 读取本地临时 server 的 `GET /doc`（OpenAPI 3.1 JSON）锁定精确 reply 路由（`/permission/:requestID/reply` vs `/session/:id/permissions/:permissionID`）与 JSON body；② 确认 `opencode --port <p>` 内嵌 TUI 与 `opencode serve` 路由完全一致，且远程回复后即时关闭 TUI 弹窗；③ 确认 `permission.asked` 挂起是否存在服务端 idle timeout；④ 复查 `1.18.15` 中 `permission.ask` 上游变更仅作记录（**依据 N7 严禁引入 `@opencode-ai/plugin`，始终直连官方内嵌 HTTP/SSE**）。
12. **Codex CLI（未安装，M1b 高优）**：① 安装最新版后核实 `[features] hooks = true` vs `codex_hooks = true` 键名；② `.codex/hooks.json` 顶层是否必须包 `{"hooks": {...}}`；③ `PermissionRequest` 精确 stdout JSON schema；④ 是否支持 `type: "http"` hook 或仅 `command`/MCP；⑤ `-c` 能否行内注入 `[hooks]` 及与 `/hooks` **trust verification hash** 首次信任自动化边界；⑥ `codex app-server` 传输方式与 `requestApproval` 精确字段。
13. **Gemini CLI（未安装，M1b 高优）**：① **`--approval-mode yolo` 下 `BeforeTool` 是否仍触发并可靠 `deny`**（若跳过则不能借其消除 `default` 模式二次确认）；② `BeforeTool` 达到 `timeout`（ms）时是 fail-open 还是 fail-closed 及最大超时上限；③ `GEMINI_CLI_SYSTEM_SETTINGS_PATH` 注入 hooks 时与 user/project hooks 的合并优先级；④ `Notification`（`ToolPermission`）精确 stdin payload 与工具名（`shell` vs `run_shell_command`）；⑤ `gemini --acp` `session/request_permission` 与 `-p --output-format stream-json` 实测。

**品牌公开前置与 v4.1 新增未核查项**：
14. `AirTTY`（暂定名）直查：`https://www.npmjs.com/package/airtty-mcp` 作者/仓库活跃度/LICENSE、`airtty.{dev,app,io,com}` WHOIS、`github.com/airtty` org、Homebrew formula、Apple App Store Connect 名称占用及 USPTO / CNIPA / EUIPO（Class 9/42）官方商标库。
15. **Tier 1 零安装 SSH `-R` 反向审批隧道兼容性（M2）**：验证主流 Linux 发行版与云厂商默认 `sshd_config`（`AllowTcpForwarding`、`StreamLocalBindUnlink`、`GatewayPorts no`）下 SSH `-R` 回传 Hook 请求的成功率，及受限时自动降级至 L3 屏幕探针的体验。
16. **`Autopilot Lite` 上下文交接与自愈收敛率（M2）**：实测 5 大 CLI 间传递“上游结论摘要 + diff 指针 + 测试输出”的 Token 增量，以及 2–3 次有界自愈重试在典型单测/编译失败场景下的自动修复率与相同错误指纹提前熔断阈值。

### 9.3 决策归档与 M0 开工前置动作

#### 9.3.1 统一决策归档表（D1–D5 + N1–N11，全部 16 项已锁定）

| # | 决策项 | 最终锁定结论 | 生效阶段 | 状态 |
| :-: | --- | --- | :---: | :---: |
| **D1** | **品牌与产品命名** | **彻底改名**，弃用 `SSH Mon`；趁 Clean Reboot 于 M0 一次性切清 Bundle ID、App Group、Keychain、URL scheme、ALPN、Bonjour、路径、共享码与 CLI | M0 | **已锁定** |
| **D2** | **macOS Direct vs MAS** | **方案 A**：Developer ID Direct 为唯一完整工作台（本地 detached daemon + Agent PTY 托管）；MAS 明确为轻量远程伴侣端（无本地 PTY/Agent 托管），绝不为沙盒妥协 daemon | M1 | **已锁定** |
| **D3** | **路线图执行顺序** | **严格顺序 `M0 → M1 → M2 → M3 → M4 → M5`**：先交付 M2（`Autopilot Lite` + 跨机 Worktree + 手机锁屏审批 + SFTP 上传续传），再交付 M3（原生 Diff 审查 + PR/CI） | 全局 | **已锁定** |
| **D4** | **重启方式与交互心智** | **Clean Reboot（零老用户兼容包袱）+ 零 AI/终端模式割裂 + 本机优先**：删除全部旧版升级迁移/三选一弹窗/纯运维开关；`This Mac` 置顶为默认一等节点，远端 SSH/Mesh 平权编排；所有会话本质都是原生终端，运行 Agent 自动渐进增强 | M0–M1 | **已锁定** |
| **D5** | **与 Orca 的关系** | **完全独立产品，不做 Orca 集成**：彻底移除 `orca.yaml` 导入、`.worktreeinclude` 兼容、Orca 只读 CLI 适配器；`ORCA-INTEGRATION-PLAN.md` 废弃归档；仅保留洁净室竞品基准与自有 `airtty.yaml` | M0 | **已锁定** |
| **N1** | **暂定品牌名** | **`AirTTY`（Provisional，`airtty` / `AIRTTY` / `AT-XXXX-XXXX` / 目录 6B）**；记录 npm **`airtty-mcp` v0.3.11 黄灯预警**，全部标识符集中于 `xcconfig` / Go 常量，保留备选短名单（`Kestrel` / `MeshTerm` 等）以便 M2 前低成本换名 | M0（M2 前终验） | **已锁定** |
| **N2** | **遗留死目录清理** | **方案 A**：打 `archive/pre-vnext-legacy` git tag 后删除 `channel-core/`（14,837 LOC）、`watch-agent/`（418 LOC）、`experiments/`（17 文件）、`assets/watch/`（2.74 MiB），移出本地 `.gitignore` `sshmon-windows/`（`src/` 6,114 / 含测试 6,295 LOC）；保留 `WatchCatalog.swift` 并重命名为 `HostSnapshotCatalog.swift` | M0 | **已锁定** |
| **N3** | **单机悬浮监控窗去留** | **方案 A**：退役 `FloatingPanelController*.swift`（**491 LOC**），**保留/合并** `FloatingMonitorPanel.swift`（**80 LOC**，`DockPanel.swift#L4` 基类），仅保留 `WorkbenchWindow` + 1 个可选 `28×76 pt` 边缘审批胶囊（默认隐藏） | M1 | **已锁定** |
| **N4** | **M4 编排与触发入口** | **先做后调（Build-First, Tune-Later）**：M1–M3 侧栏零重型占位；M4 上线放左栏底部**默认折叠区**，附带命令面板/顶栏快捷键与布局配置开关，便于后续按真实日用反馈一键切为顶栏 Popover | M4 | **已锁定** |
| **N5** | **许可协议与分发** | **暂定不开源（Closed-Source / Proprietary）**：客户端 + `airtty-server` + `airtty-netd` 全栈闭源；Self-Hosted 通过签名预编译二进制 / Docker 镜像 + 离线/在线 License Key 分发（Free 个人 ≤ 5 节点；Team 商业授权）；严格履行第三方开源许可声明（`SwiftTerm` MIT 等） | M2 | **已锁定** |
| **N6** | **首批 Tier-1 CLI 覆盖** | **全量 5-CLI Tier-1 锁定**（`Claude Code` / `Codex CLI` / `Gemini CLI` / `Antigravity CLI (agy)` / `OpenCode`）：拆 **M1a（3 个已装 CLI）+ M1b（2 个待装 CLI）** 落地；叠加 N7/N8 后 M1 合计 **`4–5 周`**（M1a `3–3.5` + M1b `1–1.5`） | M1 | **已锁定** |
| **N7** | **自研主干协议与零依赖适配** | **严格两层隔离**：上层只消费 `mesh/proto` 自研 **`AirTTY Agent Protocol v1`**（`AgentEvent` 6 类规范事件 & `ApprovalEnvelope`，严禁泄漏厂商字段）；下层每 CLI 独立隔离三件套 — **(a) 声明式能力 Manifest**、**(b) 纯 Go stdlib 薄 `AgentAdapter`（直连官方原生接口，零第三方包装 SDK / 禁止 `@opencode-ai/plugin` 等非官方 npm 插件）**、**(c) Golden Fixtures 契约测试**；ACP 仅为厂商二进制原生内置的可选底层传输；内置 **3 级自动降级**（官方阻塞 API → 官方只读事件 → 内置屏幕探针） | M1 | **已锁定** |
| **N8** | **`AirTTY Autopilot` 与分级自动审批** | **“人用 AI，不是 AI 用人”默认零摩擦编排**：一句话目标 → 简单直跑 / 多模块 **1 张紧凑计划卡** → 自动建 Worktree 与上游摘要+diff+测试输出交接 → **2–3 次有界自愈重试** → **1 份统一验收摘要**（单终端为逃生舱，手动分屏保留）；配套 **分级自动审批策略引擎**（常规只读/搜索/格式化/单测/白名单构建自动放行并审计，仅高危/歧义升级）。**工期前移**：M1a 加自动审批（`+0.5w`）、M2 前移 `Autopilot Lite`（`+0.5–1w`）、M4 收窄聚焦可视化 DAG / 热交接 / AIOps（`-0.5–1w`），`M0–M2 = 10–11.5w`、`M0–M4 = 15.5–18w` | M1a / M2 / M4 | **已锁定** |
| **N9** | **三层零强制安装远程连接** | **Tier 1** 局域网/公网/跳板机 **远程零安装**（SSH 直连 + Mac 在线经 SSH `-R` 反向隧道回传审批）；**Tier 2** 局域网双端已装 AirTTY 走 **零服务端 `SMLD` 组播自动发现**（`lan_discovery.go`）；**Tier 3** 跨局域网/NAT 仅装 **单文件静态 Go `airtty-netd`**（零 Node/Python/Docker 依赖，解锁 CGNAT 打洞/0ms 热迁移/12h PTY/GPU/合盖离线续跑/APNs）；**`airtty-server` 极轻**（单文件 Go + SQLite/MySQL，默认 P2P 直连，**1 vCPU / 1 GB RAM** 可跑） | M1–M2 | **已锁定** |
| **N10** | **零系统网络侵入 / AI 流量原生直出** | 所有 Agent CLI **100% 沿用宿主原生网络 / 系统代理 / Clash / sing-box / 企业 VPN**（`HTTP_PROXY`/`HTTPS_PROXY` 绝不修改或劫持）；AirTTY **永不创建系统级 TUN / 虚拟网卡，永不修改 OS 路由表、DNS、系统代理或防火墙规则**（`tun_bypass*.go` 仅只读探测物理网卡并仅绑定 `airtty-netd` 自身 P2P UDP 打洞 socket 以与 Clash/sing-box TUN 共存）；`airtty-netd` 严格仅承载加密 app-to-app 链路（PTY、SFTP、Hook 审批/事件、遥测快照、显式单端口转发）；**仅 `airtty hook-bridge` 自身 `127.0.0.1` HTTP 客户端禁用 `http.ProxyFromEnvironment`**，避免本地回调被代理劫持且不篡改 Agent CLI 环境变量 | 全局 | **已锁定** |
| **N11** | **暂缓 Windows GUI，专注 Apple 端** | 将 `windows/` WPF GUI 客户端**移出活跃 M5 路线图、转入 Post-M5 Backlog**（保留 `windows/` 目录完整但冻结，不删代码、不做同步 GUI 改版）；**绝不以 Windows 实机 TUN Bypass 测试阻塞 M0/M1/M2 门控**；全队 100% 聚焦 **macOS + iOS/iPadOS + Go `airtty-netd`/`airtty-server`**（仅在改动极低成本时顺手保持 `GOOS=windows` 编译通过） | 全局（Post-M5） | **已锁定** |

#### 9.3.2 M0 开工前仅剩的 3 个轻量确认 / 实机前置动作

*（全部架构与产品决策已拍板收口，无需继续讨论即可启动 M0 第一批 PR。）*

1. **确认 Apple 签名与 Team ID 凭据**：准备 `com.airtty.*`（及 `$(TEAM_ID).com.airtty.shared` / `group.com.airtty.ios`）对应的 Developer ID 公证证书与 iOS APNs/App Group 配置，随 M0 集中写入 `Config/Base.xcconfig` 与 `mesh/proto/brand.go`。
2. **补齐 2 个待装 CLI（不阻塞 M0 启动）**：本机 `claude 2.1.337`、`agy 1.5.25`、`opencode 1.18.15` 已就绪；在进入 M1b 前安装 `codex` 与 `gemini` 并确认登录态（**按 N11 锁定，Windows 实机 TUN Bypass 三场景测试已降级为非阻塞项，随 `windows/` GUI 冻结至 Post-M5 Backlog**）。
3. **安排 `AirTTY` 公开前品牌终验（不阻塞 M0/M1，最晚 M2 首发前）**：人工直查 `airtty-mcp` 活跃度、`airtty.{dev,app,io,com}` WHOIS、`github.com/airtty`、App Store Connect 名称与 USPTO/CNIPA 商标；若存在不可接受冲突，通过集中常量一键切至第 8.2 节备选短名单。
