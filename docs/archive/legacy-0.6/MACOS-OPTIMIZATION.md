# macOS 端优化方案

> 范围：`Sources/SSHMonApp`、`Sources/SSHMonCore`、`Vendor/SwiftTerm`（macOS 渲染路径），以及为 macOS 主机提供指标的 `DarwinCollectorScript` 与 `mesh/netd`。
> 基线（2026-11-23，`7154b0e`）：`swift build` 无警告；`swift test`、`go test ./netd` 全部通过。
> 标注：**已复现** = 测试已确认；**代码确认** = 代码路径可直接确认；**推断** = 读代码得出，待实测。

---

## 0. 结论

**不重写，保留架构，先修 bug，再分批局部重构。**

整体技术选型合理，问题集中在：终端渲染补丁、采集时序、重连策略、状态层刷新粒度、超大文件。全部可以按模块独立改动、独立验证、独立发布，不需要冻结新功能。

---

## 1. 技术方案

### 1.1 架构决策

| 模块 | 现状 | 决策 | 理由 |
|------|------|------|------|
| SSH 传输 | 系统 `/usr/bin/ssh` + ControlMaster 多路复用 | **保留** | 天然兼容 `~/.ssh/config`、Agent、ProxyJump、known_hosts；换 libssh2 / SwiftNIO SSH 需重做全部认证与配置兼容 |
| 认证 | askpass helper + 本地 socket + 钥匙串 | **保留** | 安全边界清晰 |
| 远端采集 | 无 Agent，`sh -s` 推送脚本 | **保留**，macOS 主机**优先 netd** | Linux 读 `/proc` 很轻；macOS shell 路径每秒十余次进程启动，netd 直接读 Mach 计数 |
| netd 采集循环 | 单 goroutine 串行 | **重构** | 慢采集阻塞 1 秒基础帧 |
| 窗口层 | AppKit 面板 + SwiftUI 内容 | **保留** | 悬浮 / 监控坞行为必须由 AppKit 控制 |
| 状态层 | `ObservableObject` + 大量 `@Published` | **重构为 `@Observable`** | 部署目标 macOS 15，字段级追踪，收益最大 |
| 终端会话 | `SSHTerminal.swift` 3962 行单类 | **拆分** | 启发式逻辑耦合，回归集中于此 |
| 终端引擎 | Vendored SwiftTerm v1.13.0 + 本地补丁 | **保留，规范补丁** | 渲染缓存 / 提交快照 / 局部重绘补丁未记录在 `UPSTREAM.md`，花屏即出于此 |
| 并发模型 | NSLock、`@unchecked Sendable`、GCD、`Thread.sleep` 轮询与 async 混用 | **暂缓** | 能正常工作；随相关模块重写时顺带改为 actor / async |
| Metal 渲染 | SwiftTerm 已有路径，当前未启用 | **暂缓，先评估** | 可能绕开 CoreGraphics 局部重绘问题，需实测稳定性与功耗 |
| 持久化 | SQLite 历史 + 原子快照 + 30 秒节流 | **保留** | 无问题 |

### 1.2 目标结构

```
SSHMonApp
├─ Windows (AppKit)        FloatingPanelController / MultiHostStripController（TrackingArea 驱动）
├─ Views (SwiftUI)         只读 @Observable 模型
├─ State (@Observable)
│   ├─ HostConnectionState   连接、诊断、告警（低频）
│   ├─ HostTelemetry         snapshot、曲线（高频，仅详情视图订阅）
│   └─ TerminalTabState      标题、活动、未读、延迟
├─ Terminal
│   ├─ TerminalConnectionDriver     直连 / 组网 / 跳板、重连、RTT
│   ├─ TerminalActivityStateMachine 纯值类型，可单测
│   ├─ TerminalTitleResolver        OSC 1/2/7、AI 会话标题
│   └─ TerminalDirectoryTracker     OSC 7、cd 推断、SFTP 同步
└─ Services                ConnectionController（新重连策略）、MonitoringServices

SSHMonCore
├─ SSHMonitorRunner        环形 stderr 缓冲、解锁后回调
├─ ReconnectPolicy         无限重试 + 上限 60 s + 抖动
└─ Collectors              Linux 脚本 / Darwin 脚本（兜底）/ netd（macOS 首选）

mesh/netd                  基础帧 goroutine + 慢帧 goroutine + 写锁
Vendor/SwiftTerm           每项补丁登记 UPSTREAM.md + 回归测试
```

### 1.3 问题清单与技术方案

#### P0 正确性

**#1 终端向上滚动花屏 — 已复现**
- 根因：行渲染缓存键为 `cacheIdentity + renderVersion`；`BufferLine(from:)` 继承源行身份（`BufferLine.swift:84`），滚动新行均由同一空白模板复制（`Terminal.swift:5317/5321/5360`）→ 历史行共享身份、版本常相同 → 命中别的行字形。另 `ObjectIdentifier` 地址复用也会撞键。
- 方案：`cacheIdentity` 改为全局递增 `UInt64`；`init(from:)` 分配新身份；新增 `init(snapshotOf:)` 仅供 `captureCommittedViewport` 只读快照保留身份；`clear()` 换新身份；缓存相关字典键改 `UInt64`。
- 文件：`BufferLine.swift`、`Apple/AppleTerminalView.swift`、`Mac/MacTerminalView.swift`。

**#2 回看历史时局部重绘错位 — 推断**
- 根因：`updateDisplay`（`AppleTerminalView.swift:1954` 附近）用活动屏幕行号计算重绘区域，未计入 `yBase - yDisp` 偏移。
- 方案：`yDisp != yBase` 时整屏重绘，或换算到视口坐标再求交。

**#3 macOS 主机速率不准 — 推断**
- 根因：`DarwinCollectorScript.swift:171` 的 uptime 为整秒；`LinuxMetricsProcessor.swift:86` 以帧间 uptime 差算速率 → 误差可达一倍，同秒两帧出现空洞。
- 方案：Darwin 帧用 `receivedAt` 差值作 elapsed；或脚本输出亚秒时间（`perl -MTime::HiRes`）。

**#4 stderr 累计 64KB 即断连且不重连 — 推断**
- 根因：`SSHMonitorRunner.swift:394-402` 累计上限触发 `.outputLimitExceeded`（`:350`）；该错误在 `SessionPolicy.swift:19` 不重试。
- 方案：改环形缓冲只保留尾部；每次启动慢通道重置 `slowError`；stderr 量不再作为断连条件。

**#5 重连 5 次即放弃 — 代码确认**
- 根因：`SessionPolicy.swift:21`，总计约 31 秒。
- 方案：指数退避上限 60 秒、无限重试、±20% 抖动；仅认证失败 / 主机密钥变化 / 配置无效停止；无网络暂停，网络恢复或唤醒后延迟 1–2 秒立即重试并重置退避。

#### P1 稳定性与性能

| # | 问题 | 方案 |
|---|------|------|
| 6 | netd `StreamMetrics`（`metrics.go:160`）慢采集阻塞基础帧（最坏 2+2×6+2.5 s） | 基础帧 / 慢帧分 goroutine，写入加锁；容器引擎不可达时退避 30 s，缓存可用 socket |
| 7 | `streamQuietTask` 旧任务 defer 清空新任务引用（`SSHTerminal.swift:1210`） | token 校验后再置空；同模式任务一并排查 |
| 8 | `docker stats --no-stream` 2.5 s 超时偏紧（推断） | 实测后提高到 4–5 s 放入慢通道，或直连 Engine API 并发拉取 |
| 9 | `onSnapshot` 持锁回调（`SSHMonitorRunner.swift:332/341`） | 锁内组装，解锁后回调 |
| 10 | Darwin shell 每秒十余次进程启动、`top -l 2` 偏重 | 优先 netd；shell 兜底：静态值只读一次、`ioreg` 每 5 s、合并 `awk`；目标被监控机采集 CPU < 1% |
| 11 | 状态层粗粒度刷新 | 迁移 `@Observable`，拆高频 / 低频状态（见 1.2） |

#### P2 能耗与可维护性

| # | 问题 | 方案 |
|---|------|------|
| 12 | 监控坞常驻 0.45 s / 0.08 s 定时器轮询鼠标（`MultiHostStripController.swift:675`） | `NSTrackingArea` 驱动悬停；定时器仅在过渡与轮播时运行 |
| 13 | `SSHTerminal.swift` 3962 行 | 按 1.2 拆为 4 个组件 + 视图文件；行为不变 |
| 14 | 其它大文件、Vendor 补丁无登记 | `SettingsView`（2468）、`SSHSFTPView`（1807）、`SSHSFTPClient`（1780）、`AppModel`（1123）按职责拆分；SwiftTerm 渲染缓存 / 提交快照 / 局部重绘补丁写入 `UPSTREAM.md` 并配测试 |

---

## 2. 操作方案

### 2.1 分支与提交

- 每个问题一个分支、一个 PR：`fix/terminal-row-cache-identity`、`fix/darwin-rate-elapsed`、`fix/reconnect-policy` …
- 提交顺序：**先提交复现测试（失败）→ 再提交修复（通过）**，便于审查与回溯。
- 重构类 PR（#11、#13、#14）**不混入行为变更**；行为变更类 PR 不顺带重构。
- Vendor/SwiftTerm 的修改单独 PR，并同步更新 `Vendor/SwiftTerm/UPSTREAM.md`。

### 2.2 每个 PR 的固定检查

```sh
# 构建与测试
CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache" \
swift build --disable-sandbox --cache-path "$PWD/.build/cache"

CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache" \
swift test --disable-sandbox --cache-path "$PWD/.build/cache"

(cd mesh && go vet ./... && go test ./...)

# 打包冒烟
./scripts/build-app.sh && open "build/SSH Mon.app"
```

要求：无新增编译警告；测试全绿；打包后真机冒烟通过。

### 2.3 分阶段执行

#### 阶段一：P0 修复（2–3 天）

| 步骤 | 操作 | 验证方法 |
|------|------|----------|
| 1 | 修 #1 缓存键 | 新测试「滚动行缓存键唯一」「快照共享身份」；手测：`seq 1 5000` 后上滑到顶再滑回，无错行 |
| 2 | 修 #2 重绘偏移 | 上滑停留，远端执行 `while :; do date; sleep 0.2; done`，视口无残影 |
| 3 | 修 #3 速率 | 被监控 Mac 上 `iperf3 -c <host> -b 10M -t 60`，曲线平稳无空洞 |
| 4 | 修 #4 stderr | 单测：持续写 stderr 超 64KB，连接保持 |
| 5 | 修 #5 重连 | 单测重连策略；真机：被监控服务器 `sudo reboot`，App 在恢复后自动续上 |

#### 阶段二：P1 稳定性与采集（3–4 天）

| 步骤 | 操作 | 验证方法 |
|------|------|----------|
| 1 | #6 netd 并发 | Go 测试：慢采集 sleep 5 s 时基础帧间隔仍约 1 s；netd 版本号 +1 |
| 2 | #8 docker 超时 | 先在 10+ 容器机器上 `time docker stats --no-stream` 取实测值再定超时 |
| 3 | #10 Darwin 减负 | 被监控 Mac 上 `top -o cpu` 对比改动前后采集进程 CPU |
| 4 | #7、#9 | 单测 + 代码审查 |

#### 阶段三：重构（1–2 周，分批）

| 批次 | 操作 | 验证方法 |
|------|------|----------|
| 3a | `HostState` → `@Observable`，拆 `HostTelemetry` / `HostConnectionState` | Instruments「SwiftUI」模板：6 台主机常驻，对比 body 重算次数与主线程占用 |
| 3b | 监控坞 TrackingArea 化（#12） | Activity Monitor「能耗影响」与「唤醒次数」对比；悬停 / 桥接区域交互回归 |
| 3c | 抽 `TerminalActivityStateMachine` 等组件（#13） | 先为现有行为补快照测试，拆分后全部通过 |
| 3d | `SSHTerminalSession` → `@Observable` | 同 3a |
| 3e | 其它大文件拆分、`UPSTREAM.md` 补登记（#14） | 纯重构，测试全绿即可 |

### 2.4 风险控制与回滚

- **开关**：新重连策略、netd 优先采集、`@Observable` 迁移期间的新旧路径，各加一个 `UserDefaults` 开关（如 `debug.reconnect.v2`），出问题可不发版直接关闭。
- **netd 兼容**：App 需兼容旧版 netd 帧格式；发布时先升 netd，再启用 App 侧「优先 netd」。
- **回滚**：每个 PR 独立可 revert；Vendor 补丁独立提交，单独回滚不影响 App 逻辑。
- **发布节奏**：阶段一单独发一版（0.6.x 补丁版），观察一周再合阶段二；阶段三按批次合入，避免一次性大版本。

### 2.5 真机冒烟清单（每次发版）

- [ ] 6 台主机（含 1 台 macOS、1 台经跳板、1 台组网节点）常驻 30 分钟，曲线连续
- [ ] 睡眠 5 分钟后唤醒，全部自动恢复
- [ ] 切换 Wi-Fi / 有线、断网 1 分钟再恢复
- [ ] 被监控服务器重启，自动续连
- [ ] 终端：长输出上滑、AI CLI 运行中上滑、vim / tmux 备用屏滚轮
- [ ] 详情面板开合 20 次，慢通道正常休眠与恢复
- [ ] 退出 App 后无残留 `ssh` / `sshmon-netd` 进程（`pgrep -fl ssh`）

---

## 3. 用户体验改进（随上述修复一并落地）

| 场景 | 现状 | 改进 |
|------|------|------|
| 服务器重启 | 约 31 秒后放弃，需手动重连 | 自动持续重试，显示「下次重试 xx 秒 · 立即重试」 |
| 唤醒 / 换网 | 首次重试常因网络未就绪失败 | 延迟 1–2 秒再试，并重置退避 |
| 终端回看历史 | 花屏、残影 | 稳定显示；远端有新输出时提示「有新输出 · 回到底部」 |
| macOS 主机网络 / 磁盘曲线 | 跳动、断点 | 平稳连续 |
| 容器 CPU | 容器多时常缺失 | 稳定显示 |
| 待机耗电 | 监控坞常驻定时器 | 空闲时零定时器唤醒 |

---

## 4. 排期汇总

| 阶段 | 内容 | 预估 | 发版 |
|------|------|------|------|
| 一 | #1–#5 | 2–3 天 | 补丁版，观察 1 周 |
| 二 | #6–#10 | 3–4 天 | 次版本（含 netd 升级） |
| 三 | #11–#14 | 1–2 周，分 5 批 | 按批次合入 |
