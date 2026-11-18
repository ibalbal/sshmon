# 2026-11-18：0.6.1 修复实时管道 64KB 缓冲导致的采样延迟、过期提示与折线图消失（build 27）

- **修复 `FileHandle.read(upToCount:)` 阻塞攒满缓冲区问题**（`SSHRuntimeServices.swift`、`SSHMonitorRunner.swift`、`SSHInteractiveConnection.swift`、`SSHCoordinator.swift`）：macOS Foundation 的 `FileHandle.read(upToCount: 65_536)` 在未遇到 EOF 时会持续循环阻塞直至攒满 64 KiB（约 18～22 秒的基础帧）才返回，导致 UI 每隔约 20 秒才收到一次快照、第 7 秒起左下角进入「已过期」状态，且因相邻采样间隔 `> 6s` 触发 `Sparkline` 断线保护而无法绘制连线。现统一改为 `SSHStreamPipe.readChunk`（基于底层无缓冲 POSIX `Darwin.read` + `EINTR` 重试），每帧 1 秒到达即刻零延迟投递。
- **实时邮箱与折线图体验优化**（`ConnectionController.swift`、`PanelView.swift`、`LinuxCollectorScript.swift`）：将快照流缓冲由 `.bufferingNewest(1)` 扩充至 `.bufferingNewest(8)` 防止同毫秒快/慢帧互相覆盖；基础流每 30 秒的 `df -Pk` / `ip address` 增加 `timeout 2` 保护避免异常网络挂载拖慢秒级循环；`Sparkline` 增加柔和渐变面积填充（Area Fill）、常驻细基线与单点指示圆点。新增 `testStreamPipeReadsEachFrameImmediatelyWithoutWaitingForLargeBuffer` 回归测试，全量 **174 项 Swift 测试**通过。

# 2026-11-18：0.6.0 工程体系全面重命名为 SSHMon（含 Xcode 工程、SwiftPM 模块与构建链路）

- **工程与构建目标全面统一为 `SSHMon`**：
  - Xcode 工程由 `ServerMonitor.xcodeproj` 迁移为 `SSHMon.xcodeproj`，共享 Scheme 迁移为 `SSHMon` 与 `SSHMonWatch`；全新克隆仓库无 `.build` 目录时直接打开 `SSHMon.xcodeproj` 编译通过。
  - SwiftPM 包名与全部模块/目录统一重命名为 `SSHMon`、`SSHMonApp`、`SSHMonCore`、`SSHMonShared`、`SSHMonPersistence`、`SSHMonAskpass`、`SSHMonWidget`、`SSHMonWatch`、`SSHMonWatchWidget` 及对应 `*Tests` 测试模块。
  - Bundle ID、URL Scheme、App Group 构建变量、本地 IPC 环境变量、应用支持目录（`~/Library/Application Support/SSHMon`）、钥匙串服务标识（`local.sshmon.*`）及 Watch 采集端（`watch-agent/sshmon_agent.py`）全部统一为 `SSHMon` / `sshmon` 命名空间。

# 2026-11-18：0.6.0 六项运维与产品关键体验补齐（build 26）

- **应用级独立 `known_hosts` 与一键主机指纹信任重置**（`SSHRuntimeServices.swift`、`SSHCoordinator.swift`、`SSHInteractiveConnection.swift`、`AppModel.swift`、`SettingsView.swift`、`GlobalSettingsView.swift`、`PanelView.swift`）：新增 `SSHKnownHostsStore`，通过 OpenSSH 双路径 `UserKnownHostsFile` 兼容读取用户 `~/.ssh/known_hosts` 的同时，将新接受的主机公钥及 `sshmon-<sha256>` 跳板内网隔离别名写入 App 私有 `known_hosts`，避免污染全局 `~/.ssh/known_hosts`。当远端重装系统或迁移 IP 触发 `SSHError.hostKeyChanged` 时，服务器配置页、跳板通道配置页及悬浮面板诊断栏均提供一键「重置主机指纹信任并重连」，调用 `ssh-keygen -R` 精确剔除对应 `host` / `[host]:port` / `HostKeyAlias` 条目。
- **远端慢采集按需休眠（On-Demand Slow Collector Hibernation）**（`LinuxCollectorScript.swift`、`SSHMonitorRunner.swift`、`ConnectionController.swift`、`AppModel.swift`）：将 30 秒一次的轻量 `df -Pk` 磁盘容量采样迁入基础流以维持全天容量展示与磁盘告警；高开销的慢采集流（`docker stats` + 最多 4096 个 `/proc/[pid]/stat` 遍历 + 传感器扫描）在主机未处于悬停详情或独立浮窗展示达 12 秒后自动挂起退出，悬停或打开详情时通过既有 `ControlMaster` 复用通道毫秒级拉起，显著降低多机常驻时远端服务器与本机 CPU 消耗。
- **跳板与唤醒并发建连限流器（`SSHHandshakeLimiter`）**（`SSHRuntimeServices.swift`、`SSHMonitorRunner.swift`、`SSHInteractiveConnection.swift`）：限制全局并发初始 SSH 握手最多 3 路、同一跳板通道（或直连域）最多 2 路，并施加 250 ms 最小错峰间隔，防止 Mac 休眠唤醒或多内网主机集中重连时触发堡垒机 OpenSSH `MaxStartups` 拒绝或 Fail2Ban 封禁。
- **Linux 虚拟文件系统过滤与磁盘容量阈值告警**（`LinuxCollectorScript.swift`、`LinuxMetricsProcessor.swift`、`AlertEvaluator.swift`、`RuntimeOptions.swift`、`MonitoringServices.swift`、`MonitoringSettingsView.swift`）：过滤 `squashfs`、`tmpfs`、`devtmpfs`、`overlay`、`nsfs`、`/snap/*`、`/run/*` 及容器 overlay 挂载点；新增 `AlertMetric.disk` 与可配置磁盘容量阈值（默认 90%，支持滞回恢复），自动评估主机上占用率最高的真实挂载点（如 `/data` 满载而面板当前查看 `/` 时仍可靠告警）。
- **启动孤儿会话与临时目录清道夫（`SSHOrphanSweeper`）**（`SSHRuntimeServices.swift`、`SSHLocalIPC.swift`、`AppModel.swift`）：在 `/tmp/sm-*` 私有目录写入包含 PID 与启动时间的 `owner.json`，App 启动时自动扫描并仅对已终止旧进程遗留的孤儿 `ssh -N` `ControlMaster` 与临时目录执行安全回收，不影响正在并发运行的其他实例。
- **定制 macOS 应用图标、全局快捷键 `⌥⌘M` 与脱敏 JSON 配置导入导出**（`scripts/generate-app-icon.swift`、`Xcode/AppIcon.icns`、`WorkspaceUtilities.swift`、`MonitoringSettingsView.swift`、`ApplicationMain.swift`）：生成包含 16–1024px 共 11 组 Retina 图层的原生 `.icns` 图标并接入打包脚本与 Xcode 工程；基于 Carbon `RegisterEventHotKey` 实现可开关的全局快捷键 `⌥⌘M` 一键唤起/收纳悬浮监控；支持将服务器、跳板通道、监控坞与告警运行策略导出为脱敏 `.json` 归档（严禁包含密码、私钥内容或 Watch Bearer Token）及无损去重合并导入。
- **测试与构建验证**：全量 **173 项 Swift 单元测试**（新增覆盖双路径带空格 `ssh -G` 参数与 `ssh-keygen -R` 精确剔除、孤儿目录回收、单跳板并发限流上限、虚拟文件系统过滤、磁盘阈值滞回告警、脱敏 JSON 配置导入导出与去重合并）及 **7 项 `watch-agent` Python 测试** 全部通过（0 失败，无新增并发警告）。重新生成并校验 `0.6.0（build 26）` 通用包 `build/SSH Mon.app`、`build/SSH Mon Demo.app` 及 `build/SSH-Mon-0.6.0-macOS-universal.zip`。

# 2026-11-18：0.5.0 核心运行时内存泄漏修复与 CPU / 能耗优化

- **修复 SSH 管道句柄与后台读线程引用环泄漏**（`SSHMonitorRunner`、`SSHInteractiveConnection`、`SSHCoordinator`）：子进程启动后立即关闭父进程持有的 `Pipe` 写端（及输入管道读端），确保远端断开或进程终止时立即触发内核 EOF；GCD 读取闭包改为 `[weak self]` + `read(upToCount:)` + `defer` 关闭读端，并避免在会话存活期内无限累积 `ssh -O check` 探测 `Process` 实例，根除重连场景下泄露阻塞线程、文件描述符与 `LinuxMetricsProcessor` 内存的问题。
- **消除未显示独立浮窗的后台视图内存与每秒唤醒**（`FloatingPanelController`）：初始化和未显示状态下不再提前创建 `NSHostingView(ServerDetailWorkspace)`，仅在实际 `show()` 或快照导出时挂载，并在无终端会话 `hide()` 时释放视图树。
- **消除 `O(N × 16 Hz)` 全局 `AppModel.objectWillChange` 重绘风暴**（`AppModel`、`HostState`、`MonitorDockView`、`PanelView`）：`HostState.apply()` 对未变化状态字段去重并合并短历史数组赋值；`AppModel` 仅中继连接状态、告警与偏好变更（常态每秒指标更新不再触发全局 `AppModel` 重绘，由新增回归用例断言为 0 次）；展开监控坞合并单一定时上下文，所有 `TimelineView` 在无监控连接时自动 `paused` 休眠。
- **采集解码与解析热路径加速**（`LinuxFrameDecoder`、`LinuxMetricsProcessor`、`SSHOutputSanitizer`）：分帧器由逐字节 `append` 改为分片换行扫描并跳过无必要的双份 JSON 拷贝；`SSHOutputSanitizer.clean` 与 `LinuxMetricsProcessor.clean` 增加纯可打印 UTF-8 零正则零拷贝快速路径（消除数千个进程名的逐次正则开销），并将 `df` 正则与容器 `JSONDecoder` 提升为预编译/批复用。
- **SQLite 批处理与桌面定时器低功耗优化**（`HistoryStore`、`MultiHostStripController`、`MonitoringServices`）：`HistoryStore.append(samples:)` 将 `samples` 与 `minutes` 预编译语句提升至事务循环外复用（`sqlite3_reset`）；监控坞定时器去除每秒 10 次无结构 `Task` 分配，增加系统 `tolerance` 合并，空闲轮播自动降频至 `0.45s`、仅悬停交互期升至 `0.08s`，休眠时彻底停止；`MonitoringServices.shutdown()` 补齐 `widgetReloadTask` 取消。
- 全量 **167 项 Swift 单元测试**（含新增分片/非 UTF-8 解码快速路径、隐藏浮窗零挂载与常态零全局重绘回归测试）与 7 项 Python 测试全部通过，重新生成并校验 `build/SSH Mon.app`、`build/SSH Mon Demo.app` 及 `build/SSH-Mon-0.5.0-macOS-universal.zip`。

# 2026-11-18：0.5.0 正式更名 SSH Mon、跳板收版与苹果企业级控制台重构

- 统一全项目软件名称为 **SSH Mon**（涵盖 macOS 主程序包 `SSH Mon.app`、演示包 `SSH Mon Demo.app`、跳板预览包 `SSH Mon Jump Preview.app`、应用菜单栏/窗口标题、控制台品牌区、桌面 Widget、Apple Watch 应用与表盘组件及 `watch-agent`），同时保持原有 `CFBundleIdentifier`、Keychain 服务名与本地历史目录兼容，不丢失既有服务器配置或凭据。
- 完成单跳 SSH 跳板通道正式收版（0.5.0 / build 25）：补齐已绑定通道在不解绑前提下单独清除钥匙串凭据（`forgetJumpChannelCredentials`）、交互式终端同步遵循单机“使用已保存的凭据”开关、跳板模式下目标用户名缺失提示文案，以及多跳板通道重叠内网 IP 信任与凭据清理隔离测试。
- 全面重构管理控制台（`SettingsView`、`SettingsComponents`、`GlobalSettingsView`、`PanelPreferencesEditor`、`MonitorDockSettingsView`、`MonitoringSettingsView`、`WatchBridgeSettingsView`）：采用 macOS 统一无分割线标题栏（`fullSizeContentView` + `.unified` toolbar）、256 pt 三段式侧边栏（服务器资产 / 网络与拓扑 / 系统与工作台一级直达）、连续圆角分组卡片（Inset Grouped Cards）、链路拓扑提示条、无刻度步进滑块与深浅色自适应高对比度主按钮。
- 真实 `NSWindow` + `NSHostingView` 离屏渲染检查覆盖深/浅色服务器连接页、新建服务器页、SSH 跳板通道页、默认悬浮面板、统一监控坞、历史与告警策略、Apple Watch 共享共 8 张快照，确认排版、图标、对比度与按钮层级正常。
- 全量 165 项 Swift 单元测试与 7 项 `watch-agent` Python 单元测试全部通过（0 失败）；`ServerMonitor.xcodeproj` 与四份 `Xcode/*-Info.plist` 重新生成并通过 `plutil -lint`。受当前沙箱嵌套限制，`xcodebuild` 的 `swift-plugin-server` 宏插件未在沙箱内完成编译，需在常规本机环境复跑 `scripts/build-xcode.sh`。
- 生成 `build/SSH Mon.app`、`build/SSH Mon Demo.app` 及通用归档 `build/SSH-Mon-0.5.0-macOS-universal.zip`（0.5.0 / build 25）；解压验证 `ServerMonitorApp` 与 `ServerMonitorAskpass` 均含 `x86_64 + arm64`，全架构 `codesign --verify --strict --all-architectures` 与 `Info.plist` 校验通过。仍为本地 ad-hoc 签名，未做 Developer ID 公证；多跳板真实并发网络互通仍待目标环境实测。

# 2026-11-17：0.4.2 闪烁光标与紧凑上下留白

- 将初始常亮竖线（DECSCUSR 6）改为原生 blinkBar，保留远端 TUI 的光标控制。
- 正文顶部/底部各 14 → 4 pt，工具栏 42 → 34 pt，状态栏 27 → 22 pt。整体窗口大小与左右布局保持。
- 13 项终端测试通过，新增检查真实 opacity 闪烁动画、持续时间、往返属性及字号变化后动画保留；其余 PTY、滚动、选区与窗口回归继续通过。
- 0.4.2（22）通用包已生成并通过解压完整性、App / Askpass 全架构签名验证。保留旧包；当前仍为未公证的本地测试签名。
- 日志：.build/terminal-spacing-tests.log、.build/terminal-spacing-xcode.log、.build/terminal-spacing-universal.log。

# 2026-11-17：0.4.1 终端操作、输出与滚动

- 同窗布局保持；终端采用更稳的石墨底色、统一 SF Mono 13 pt、1.12 倍行高、42 pt 工具栏和 27 pt 状态栏。连接状态不再混入正常 shell 输出。
- 旧的常驻粗滚动轨道改为原生 overlay 细滚动条，悬停或滚动时显现，850 ms 后淡出；触控板累积像素到行，鼠标线性滚动，消除 3/10/整页速度跳变。
- 修复引擎未设置 userScrolling 导致新日志抢走历史视口。查看历史时保留位置，显示历史距离与新输出入口；一键回到底部恢复跟随。正常 shell 下选区在连续输出期间保留，空选区复制不再清空剪贴板。
- 增加原生查找、选区复制、字号重置及终端焦点下的 ⌘F、⌘+/−、⌘0、⌘K；缩放复用尺寸更新，不重置全屏应用。明确打开终端时激活应用，单纯悬停不激活。
- 154 项完整测试通过，覆盖真实 PTY、历史锚定、新输出提示、选区保留、备用屏幕缩放和滚动分辨率；Xcode 三 target 构建通过。显式激活及查找输入焦点修正后的 12 项终端回归再次通过，见 .build/terminal-polish-focus-tests.log。
- 原生 localhost 实测：160 行测试输出、分段实时输出、上滚保留原行、有新输出提示、返回最新、79 × 32 → 75 × 30 字号放大、⌘0 恢复、⌘F 原生查找均通过。查找框也计入服务器输入锁定范围。此前未激活窗口时连接一直等待，打开设置激活应用后立即连通，已补上显式终端激活。
- 最终 0.4.1（21）通用测试包已生成：build/SSHMon-0.4.1-macOS-universal.zip。App 与 Askpass 包含 arm64 / x86_64；解压后严格签名验证通过，资源、许可证及二进制一致性检查通过。包内无配置、凭据、日志或数据库，仍为未公证的本地测试签名。
- 本次未修改远端 shell 配置，也不美化/重写远端命令、提示符或输出字节。SwiftTerm 补丁记录于 Vendor/SwiftTerm/UPSTREAM.md。
- 日志：.build/terminal-polish-full-tests.log、.build/terminal-polish-tests.log、.build/terminal-polish-xcode.log；通用包构建见 .build/terminal-polish-universal.log。

# 2026-11-17：0.4.0 交互统一、真实 SSH 与自动监控

- 修复展开终端跳过外部点击收起的问题；增加切换外部应用时关闭共享详情，监控条与缓存会话保留。原生认证窗口提高到 modalPanel，窗口内部点击与菜单不触发误关闭。
- 新增可持久化的详情左上角锚点。拖放后跨主机、收起终端、隐藏重开保持位置，不再强制贴回监控条；底部复位与监控条单独复位入口已接入。主机切换、屏幕移除、反转动画、会话保留包含回归测试。
- 监控、监控条、终端小按钮共用 24 pt 命中区域、悬停/按下反馈、焦点描边和减少动态效果适配；设置保留已有原生控件、侧边栏状态与输入校验。
- 明确打开终端自动聚焦；真实 SSH 登录成功后启动该主机尚未运行的独立监控连接，避免用户再操作一次。悬停未连接主机不触发认证。
- 本机 localhost 实测：核对 ED25519 指纹与 /etc/ssh 公钥一致后登录，终端返回 SSHMON_LOCAL_OK、Darwin、真实 /dev/ttys 设备、35 × 78 PTY、6 核与 8589934592 字节内存。终端执行 sleep 期间左侧监控继续采样；切换 Finder 后详情关闭，监控条继续显示实时数据。
- macOS 基础采集通过远端 uname 自动选择，返回真实 CPU、负载、内存、Swap、网卡计数和 df 容量；温度、进程、Docker、磁盘 I/O 暂不支持并明确标记。Linux 原有采集保持。新增命令格式、Swap 单位、网络字节、CPU 有效范围测试；无需安装 Agent。
- 完整 148 项测试通过；补充拖动暂停切换回归后，11 项位置/终端专项测试再次通过（新增 1 项，共 149 项）。Xcode macOS App / Askpass / Widget 构建通过。日志：.build/interaction-final-tests.log、.build/interaction-xcode.log。通用发布构建与压缩包验证另见 .build/interaction-universal.log。
- 最终通用包 0.4.0（20）已生成：build/SSHMon-0.4.0-macOS-universal.zip。App / Askpass 均含 arm64 与 x86_64，解压后两者所有架构的严格签名验证通过，二进制与打包前一致，终端资源和 MIT 许可证完整。包内不包含配置、日志或历史库。未做 Developer ID 公证。
- 最终通用 App 原生运行复验：打开终端后监控自动启动，网卡默认 en0，出现真实上下行速率；此前缺失的本机采样已恢复。
- GUI 的本机测试配置 Local SSH Test 保留在当前用户配置中，未把地址、账号、凭据、数据库或日志打入发布包。没有修改其他三台主机配置。

# 2026-11-17：明确收窄原监控信息列

- 根据用户反馈，将 SSH 展开时左侧原监控列从默认 320 pt 收至 240 pt（减少 25%），不再仅收窄 40 pt。80 pt 全部分配给终端，整体展开窗口仍为 961 pt；收起恢复原设置。
- 内边距 15 → 12 pt、标题间距和 CPU/内存间距随现有动画进度连续压缩，保持文字字号。温度装饰图标同步淡出/收拢，为负载值留出空间，避免窄列把 0.84 截成省略号。
- 142 项完整测试通过。窄列细节修正后 6 项终端测试再次通过；macOS Xcode 与开发包构建、签名检查通过。
- 原生预览已打开核对：左监控列实际 240 pt，终端增至 78 列；CPU、内存、负载 0.84、温度 56°C、网络、磁盘及容器/进程数值可读。主机长标题仍按已有规则中间截断，右侧终端标题显示完整主机名。
- 0.28 秒同步宽度动画、原会话/输出保留及独立监控/终端 SSH 连接机制不变。
- 日志：`.build/ssh-narrow-tests.log`、`.build/ssh-narrow-ui-tests.log`、`.build/ssh-narrow-build.log`、`.build/ssh-narrow-xcode.log`。

# 2026-11-17：收窄监控列与同步展开动画

- 默认监控列在展开终端时由 320 pt 平滑收至 280 pt，让出的 40 pt 分配给终端；整体展开窗口预算仍为 961 pt。收起恢复原宽度与位置，不修改保存的主机面板宽度。
- 新增 ServerDetailPresentation：同一时钟同步原生窗口、监控列与终端淡入，约 0.28 秒缓入缓出；从首个渲染帧开始计时，避免原生视图冷启动消耗动画。支持中途反向；系统减少动态效果开启时直接切换。
- 同一主机展开/收起保留原 NSHostingView 与终端模拟器。动画期间冻结终端内部几何，结束后只同步最终 PTY 尺寸；输入焦点和独立 SSH 连接隔离保持既有规则。
- 完整测试 142 项通过，0 失败。首次渲染时钟调整后，终端相关 6 项再次通过。新增覆盖宽度重新分配、连续反向、输出/视图保留、关闭后复原及几何冻结解除。
- 开发包构建/签名和 macOS Xcode 构建通过。
- 原生 UI 已检查：展开后监控列为 280 pt，CPU/内存/网络/磁盘/容器/进程仍可读，终端为 73 列；收起恢复 320 pt，再展开仍保留同一演示会话。当前演示保持展开供查看。
- 日志：`.build/ssh-animation-tests.log`、`.build/ssh-animation-ui-tests.log`、`.build/ssh-animation-build.log`、`.build/ssh-animation-xcode.log`。

# 2026-11-17：终端合并到同一服务器详情窗口

- 默认展示改为监控坞 + 一个复用详情窗口。终端区域在原窗口右侧展开，收起恢复窄版位置；删除独立 SSHTerminalController/NSPanel，不再新建第三个终端浮窗。
- 监控列保留原 v2 模块与配置宽度；同一外轮廓、内部细分隔线。展开时避免覆盖监控坞的主机入口。
- 展开状态下允许悬停切换服务器；终端持有键盘焦点时取消待切换悬停，仅明确点击可换目标。终端输入区排除窗口拖动，并保留方向键/回车/Esc 的终端语义。
- 每台主机复用自己的 SSHTerminalSession 和输出。未打开过的终端只显示连接入口；切换、收起和关闭详情不结束既有会话，不重放命令。
- SSHInteractiveConnection 与监控采集保持原有隔离：独立进程、私有 mux socket、认证请求范围；界面合并未复用监控的 SSH 连接。
- 完整 Swift 测试：140 项通过、0 失败。新增覆盖悬停/焦点保护、展开/收起状态、边缘与副屏布局、同一窗口身份不变、每机输出保留、未开启主机不自动连接、监控连接代次不变。
- 当前架构开发包构建及本地签名检查通过；macOS App/Askpass/Widget 的 Xcode 构建通过。
- 原生 UI 已检查：从 production-01 原有详情展开，左右内容位于同一个“服务器详情”窗口，左侧原模块保持；production-02 同样可原位展开，右侧保留 DEMO 标识。未把桌面自动化观察当成真实 SSH 连通性证据。
- 演示版已经打开供查看。实际远程服务器认证、远端交互程序、Intel 与多显示器实机仍待目标环境验收。
- 日志：`.build/ssh-workspace-tests.log`、`.build/ssh-workspace-build.log`、`.build/ssh-workspace-xcode.log`。

# 验收记录

本记录区分源码实现、当前工具环境检查和真实用户环境实测。单元测试或编译成功不等于真实桌面/SSH 端到端通过。

## Phase 1 — 已通过可执行检查

日期：2026-11-15。

| 检查 | 独立验收结果 |
| --- | --- |
| `swift test --disable-sandbox` | 14 个测试，0 失败 |
| `bash scripts/build-app.sh` | 成功，退出清理修复后重新打包成功 |
| App 与 helper 的 `codesign --verify --strict` | 通过，本地 ad-hoc 开发签名 |
| Info.plist `plutil -lint` | 通过 |
| Mach-O 架构与最低系统 | arm64，minos 15.0 |
| 主机校验、凭据参数与文件、私有窗口 API 静态检查 | 未发现关闭主机校验、凭据写入 argv/环境/普通文件、私有置顶 API |

已修复并复核：认证成功前误存密码、Keychain 保存拒绝阻断登录、过期保存凭据重输入口、服务器切换旧结果回写、旧认证请求取消新窗口、IPC fd 复用竞态、退出未等待清理。

认证测试使用合成凭据和内存存储；未向真实 Keychain 写入测试密码。实际构建的 helper 可读取代码签名 hash，错误调用上下文会退出。

## Phase 2–3 — 当前环境可执行检查通过

日期：2026-11-15。最新全量 `swift test --disable-sandbox --cache-path "$PWD/.build/cache"`：35 个测试、0 失败（布局 3、Linux 指标 11、SSH 认证 14、会话策略 7）。App、Core 和 askpass helper 均编译成功，`bash scripts/build-app.sh` 重新生成开发包；App 与 helper 的 `codesign --verify --strict`、Info.plist `plutil -lint` 均通过。

Phase 2 检查覆盖 CPU 与速率差分、首帧/重启/计数重置、内存降级、进程名括号与 PID 复用、磁盘和路径、容器单位与整机 CPU 口径、无温度/过期状态、有界 NDJSON 分帧、千级进程以及实际 sh/awk 语法。快慢指标分离复用会话的实现已复核；真实 Linux 输出和性能仍待交叉核对。

Phase 3 源码复核覆盖逐主机状态仓库与 generation、设置切换不终止其他主机、编辑先等待旧连接结束再重置快照、删除先停止再调用按服务器清理所有历史凭据上下文的 API（删除失败保留配置以便重试）、FIFO 认证及取消隔离、认证窗口关闭后释放内容视图、传输错误有限退避与稳定连接预算重置、休眠/网络暂停恢复、面板和多机条位置约束、模块顺序隐藏及旧配置迁移。认证队列、退避、布局和配置迁移有单元测试；HostState/AppModel 的窗口与真实会话交互尚未端到端执行。深色、浅色、跟随系统选项已编译，主题与模块配置有序列化测试；实际颜色、键盘与 VoiceOver 体验仍待桌面验收。

凭据删除 fence 用例验证取消等待在途保存、结束的旧连接不能在删除后再写回，以及删除 A 的所有上下文不会影响 B。测试使用内存凭据存储；没有将合成密码写入真实 Keychain。

## Phase 4 — 本地持久化与运行选项

2026-11-15 20:12 root 独立运行完整 SwiftPM 测试：**57 项、0 失败**，App、Core、helper、Shared 和 Persistence 全部编译通过。随后 no-UI 查询策略小修的定向测试通过；`ssh -G -F /dev/null -o UseKeychain=no -o AddKeysToAgent=no localhost` 退出 0，只解析配置，没有连接服务器。

SQLite 实际测试覆盖重启、并发、事务回滚、NULL、参数绑定、嵌入 NUL、保留清理、限制查询、250ms busy timeout 和未知 schema；共享快照覆盖原子文件、大小/格式校验及单机损坏隔离。告警测试覆盖连续新鲜样本、缺失/过期、恢复阈值和跨重连冷却。App 源码检查覆盖有界写入邮箱、会话/时间戳去重、断线快照与采样时间、删除 flush 屏障、通知投递前会话与时效检查，以及 DEMO 不写真实数据。

当前无图形会话中 `LAContext.interactionNotAllowed` 设值后无法稳定读回 true。生产代码仅在该状态成立时附加现代 context，否则使用仍可用的查询级 `kSecUseAuthenticationUIFail` 回退；自动模式另禁用系统 SSH 的 UseKeychain/AddKeysToAgent。该回退有 SDK 弃用警告，已明确保留原因。测试验证请求配置、凭据标识和 SSH 参数，不将其宣称为真实 Keychain/第三方 agent UI 验收。

CPU/内存历史已在悬浮面板提供 1 小时/24 小时入口；网络与磁盘仍为 60 秒曲线。通知权限只由用户主动开启触发；登录启动与逐主机启动恢复选项已编译，真实系统授权和登录启动未执行。原生 Widget、App Group 和正式公证尚未验收。

## Phase 5–6 — 小组件工程与开发包交付

2026-11-15 20:25 root 独立全量测试：**61 项、0 失败**，日志 `.build/final-tests.log`。新增四项小组件数据测试覆盖受限只读目录、损坏/schema/符号链接、主机 UUID 和深链接、曲线缺口。

真实 `ServerMonitor.xcodeproj` 包含 App、helper 和 Widget 三 target。`scripts/build-xcode.sh` 在 `CODE_SIGNING_ALLOWED=NO`、arm64 下实际 `BUILD SUCCEEDED`；`xcodebuild -list` 成功。已检查 helper 嵌入 `Contents/Helpers`、扩展嵌入 `Contents/PlugIns`、Widget 的 `com.apple.widgetkit-extension` 声明及 plist/project 语法。日志 `.build/widget-xcode-build.log` 与 `.build/widget-xcode-list.log`。Widget 只链接 Shared，无 SSH、Keychain、Core 或 SQLite 依赖。

root 执行 `CONFIGURATION=release bash scripts/build-app.sh` 以及 `bash scripts/build-universal.sh` 成功。最终开发 App 和 helper 均为 **arm64 + x86_64**，两个主 App Mach-O 的 `minos` 均为 **15.0**，两架构 `codesign --verify --strict --all-architectures` 通过。Shell/Python 构建脚本、plist 与本地文档链接检查通过。

交付 `build/Server Monitor.app` 与 `build/ServerMonitor-0.1.0-universal.zip`。该通用包为本地 ad-hoc 开发签名，包含悬浮 App/helper；Widget 扩展使用另一个 Xcode 构建。当前未配置有效 Team/App Group，不宣称 Widget gallery、共享读取或系统跳转已经验收。Intel 仅交叉编译，没有实机运行；正式 Developer ID、公证和性能矩阵均未完成。

## 0.1.1 — 设置分离、密码输入与粘贴

2026-11-15 21:27 全量测试：**71 项、0 失败**，日志 `.build/settings-pages-tests.log`。新增四项单次密码提交测试和六项默认面板/主机覆盖测试，覆盖密码一次性消费、主机确认、目标与认证类型校验、默认值传播、自定义隔离、恢复默认、旧配置迁移、重启与穿透安全策略。测试不使用真实服务器凭据。

左下角独立设置页、逐主机连接/面板页面、原生安全密码框、主菜单编辑响应链及密码框粘贴/全选已编译。键盘与右键粘贴尚未在真实窗口中实测。默认设置立即应用于继承主机，手动修改面板或宽度创建主机覆盖；默认值不包含窗口位置。

最终 Universal Release 与 App/helper/Widget 三 target Xcode 构建成功，日志 `.build/settings-pages-release.log`、`.build/settings-pages-xcode.log`。交付版本为 0.1.1（build 2），通用开发包为 `build/ServerMonitor-0.1.1-universal.zip`；Widget 签名与实机限制沿用上节说明。

对用户指定测试服务器的只读 SSH 探测在进入认证前返回 `Operation not permitted`；未使用所提供的密码，未修改服务器，也未将凭据写入项目。`scripts/check-server.sh` 已通过 Bash 语法检查，可在正常 macOS 终端交互式输入密码，读取 Linux 指标；它没有在远端运行，不代表实际采集成功。

## 0.1.2 — SSH 重复认证与连接中断修复

2026-11-15 21:48 全量测试 **80 项、0 失败**，日志 `.build/ssh-hotfix-tests.log`。新增加的 9 项用例涵盖系统 SSH 参数解析、缺失 master 时的真实进程失败路径、keyboard-interactive 普通密码与 OTP 区分、已保存表单延后连接的一次性密码、替换/删除/退出清理及带阶段的脱敏诊断。

已实际复现两个 OpenSSH 参数语义问题：`ControlMaster=yes` 后再加 `-M` 会输出 `controlmaster ask`；`ProxyJump=none` 在前会让后面的 `ProxyCommand=/usr/bin/false` 被忽略。修复后，生产参数经系统 `/usr/bin/ssh -G` 验证 master 为 true、复用客户端为 BatchMode=yes 且使用 false proxy；缺失 master 的进程测试确认执行 `/usr/bin/false` 并退出 255，不发起新的服务器网络连接。这些本地检查不等于真实 SSH 端到端验收。

“保存配置”改为仅在内存暂存未验证密码，供该主机下一次手动开始监控使用；不会随元数据写盘。替换、删除、忘记凭据或正常退出时清除；勾选记住仍需有效采集帧后才写入钥匙串。识别明确带用户名/主机的 `(user@host) Password:`，验证码和其他挑战仍单独输入。SSH 失败会显示阶段与已脱敏的 stderr，自动重连需要认证时保留上一次失败诊断。

Universal Release 与 App/helper/Widget 三 target Xcode 构建成功；日志 `.build/ssh-hotfix-release.log`、`.build/ssh-hotfix-xcode.log`。产物为 `build/Server Monitor.app`，0.1.2（build 3），arm64 + x86_64，本地 ad-hoc 签名；归档 `build/ServerMonitor-0.1.2-universal.zip`。

用户再次授权后重试测试服务器探测，仍在认证前报 `Operation not permitted`。申请 `ssh-keyscan` 的沙箱外权限被当前自动审批策略拒绝（`sandbox_approval: false`），未使用服务器密码，未通过其他渠道绕过限制。因此服务器密码登录、指标真实采集和 GUI 端到端验证仍未完成。

## 0.1.3 — 配置窗口布局与外观

用户反馈 0.1.2 已能连接服务器；这是用户侧确认，并非当前工具环境中的端到端实测。

配置窗口改为 216 pt 侧边栏、分组表单和固定操作区。添加、连接、单机面板、默认面板、多机条、运行与通知页复用统一标题/字段/设置行。侧边栏支持搜索及实际连接状态；高级凭据选项折叠，外观编辑提供不含虚构监控数值的示意预览。密码仍使用原生 NSSecureTextField，新增无边框呈现与焦点回调，不改变 SSH 提交链路。

2026-11-15 22:08 全量测试 **80 项、0 失败**；没有新增只映射布局实现的测试。日志 `.build/settings-redesign-tests.log`。Universal Release 与 App/helper/Widget 三 target Xcode 构建成功，日志 `.build/settings-redesign-release.log`、`.build/settings-redesign-xcode.log`。新共享组件已纳入实际 Xcode 工程。

选定色值的 sRGB 对比度检查：浅色次要文字 5.91:1、深色次要文字 7.87:1、密码占位文字 6.20:1/7.07:1、主按钮文字 5.64:1/12.03:1。输入框支持系统增加对比度设置；无自定义持续动画或装饰透明材质。色值检查不是运行截图验收。

交付 `build/Server Monitor.app`，0.1.3（build 4），arm64 + x86_64，及 `build/ServerMonitor-0.1.3-universal.zip`。App/helper 的全架构 ad-hoc 签名检查与归档一致性检查通过。

尝试使用桌面自动化查看现有 App，工具返回 `CUA_REPL_ENABLED_SURFACES is required`，本会话没有可用的桌面表面。没有生成真实截图，因此未将键盘导航、密码粘贴、新布局实际尺寸与颜色、系统缩放宣称为实机通过。

## 0.1.4 — 设置交互细节打磨

2026-11-15 22:44 全量测试 **80 项、0 失败**，日志 `.build/settings-polish-tests.log`。Universal Release 与 App/helper/Widget Xcode 构建成功，日志 `.build/settings-polish-release.log`、`.build/settings-polish-xcode.log`。本轮未增加仅映射 UI 实现的测试；实际键盘/鼠标与窗口视觉仍未验收。

复用输入组件补齐端口/搜索焦点、悬停、禁用、无效输入与辅助说明；侧边栏补齐按下与焦点状态、Esc 清除与搜索空状态。保存完成反馈由对应服务器保存任务结束触发，编辑后清除；保存前使用归一化副本，避免修改字段而触发密码清理。SSH、密码提交及钥匙串流程未更改。

诊断默认折叠，复制仅发生于用户点击，内容为已有 SSH 层脱敏输出，不读取剪贴板。模块排序使用原生 ControlGroup，补充模块计数与全部隐藏提示；紧凑预览与展开预览使用不同布局，明确无实时数据。新增色彩过渡受减少动态效果设置约束，未引入持续动画。

交付 `build/Server Monitor.app`，0.1.4（build 5），arm64 + x86_64，以及 `build/ServerMonitor-0.1.4-universal.zip`。全架构 ad-hoc 签名及归档内容一致性检查通过。桌面自动化不可用的限制未变化，未生成真实运行截图，不将编译或测试通过当作视觉验收通过。

## 0.1.5 — 独立 SSH 超时、本地空间错误与设置分类

用户提供的第二台服务器诊断包含创建 `sm-*` 目录时的 Cocoa 磁盘空间不足错误。新增分类将 Cocoa 640、POSIX ENOSPC/EDQUOT（含底层 NSError）识别为 Mac 本地存储不足，本地准备/权限错误不再走网络重试，也不会显示为认证失败。对应回归使用故障注入模拟第二台目录创建失败，验证首台目录仍存在且权限为 0700，不填满真实磁盘、不建立 SSH 连接。

随后用户提供“读取监控数据超时 / mux Broken pipe”诊断，并要求每台服务器独立设置超时。新增 `connectionTimeoutSeconds`，默认 30、范围 5–300 秒，贯穿 UI、元数据、SSH 参数和采集看门狗。首帧等待使用设定值，已运行数据流至少保留 20 秒容忍；首次无数据与采样中断分别报告。旧主机/SSH 配置缺字段时采用 30 秒，不丢失原有服务器。调整超时或显示名称不更改凭据命名空间，也不清除尚未使用的表单密码。

用户主动勾选记住的密码，在 app 自己的 SSH master 完成登录且 `ssh -O check` 成功后提交钥匙串，不再等待 Linux 基础帧。认证未完成不保存；失败和删除的保存 fence 保留。后台请求人工认证使用独立错误类别，错误密码、身份拒绝和用户取消不再混成“需要认证”。这替代较早阶段等待有效采集帧才提交的实现。

设置分类与单机页面的 Picker 标签隐藏，仅显示实际可点击的分段选项，辅助功能名称保留。2026-11-15 23:13 全量测试 **91 项、0 失败**；日志 `.build/connection-settings-tests.log`。新增 11 项涵盖磁盘错误、两主机目录隔离、超时持久化/旧版本迁移、凭据隔离、首帧/运行期看门狗、有界重试及真实系统 `ssh -G` 的单机超时隔离。

Universal Release 与 App/helper/Widget Xcode 三 target 构建成功；日志 `.build/connection-settings-release.log`、`.build/connection-settings-xcode.log`。交付 `build/Server Monitor.app`，0.1.5（build 6），arm64 + x86_64，及 `build/ServerMonitor-0.1.5-universal.zip`；全架构开发签名、归档校验与成品一致性检查通过。

仅清理本项目 `.build` 下四个可再生 ModuleCache/index 目录，保留源码、成品和验证日志；构建会重新生成部分缓存。用户也自行释放了磁盘空间，最终检查剩余约 8.2 GiB。未检查或删除其他个人文件。

对第二台私网服务器的只读 `ssh-keyscan` 仍被本会话网络限制拒绝（EPERM），未使用其密码，未修改服务器。尚未完成第二台服务器的真实采集、双机连续运行和窗口交互验收，不能将单元测试或延长超时表述为第二台已恢复。

## 0.2.0 — 统一监控坞、轮播与共享详情

默认以一个监控坞列出全部服务器，展开支持滚动、搜索、收藏、异常筛选；收起为 500 × 56 pt，默认 5 秒轮播，可按 2–60 秒配置、固定主机或逐台排除。排除主机仍留在完整列表。悬停预览、点击保持、Esc/外部点击关闭、独立显示及一键收纳使用现有 HostState，不额外建立 SSH 会话。升级后收纳旧版自动打开的窗口，保留外观和位置；新明确选择的独立窗口单独持久化。

全量测试 **108 项、0 失败**，日志 `.build/dock-tests.log`。新增 17 项覆盖默认与旧配置、范围与去重、40 台主机完整保留、5 秒循环及手动切换、悬停/菜单/拖动暂停、完整间隔恢复、250/350 ms 预览时序、跨间隙移动、保持/关闭、增删排序、全排除、关闭轮播、禁用悬停、百主机高度及负坐标屏幕布局。时间和屏幕策略为纯逻辑测试，不等于真实鼠标时序或多屏实机验收。

Universal Release 与 App/helper/Widget 三 target Xcode 构建成功，日志 `.build/dock-release.log`、`.build/dock-xcode.log`。交付 `build/Server Monitor.app`，0.2.0（build 7），arm64 + x86_64，以及 `build/ServerMonitor-0.2.0-universal.zip`。全架构 ad-hoc 签名、归档完整性及主程序/helper/plist 与 App 成品一致性通过。

本轮桌面自动化已可用。在独立 bundle ID `local.servermonitor.demo` 的六主机 Demo App 中实际检查：展开六行与对齐、收起为单行并观察到自动切换、点击主机打开详情、Esc 关闭、独立显示创建指定主机浮窗、监控坞菜单直接进入对应设置页、每台停留从 5 秒调整为 6 秒、展开开关、搜索 worker 及 Esc 清除。操作了“收纳所有独立浮窗”，但未独立枚举全部窗口作数量断言。演示使用明确标记的样例数据，不加载真实主机配置、不建立 SSH、不使用服务器密码。

真实窗口检查发现并修复展开/收起不同步：Combine 的 willSet 通知中读取旧模型，叠加 NSHostingView 固有尺寸，使收起后仍显示旧内容且窗口过高。改为发布完成后同步最新模型，关闭 hosting 的固有尺寸控制；复测实际收起截图为 1000 × 112 像素（500 × 56 pt）。同时修复预览底部“收起”误改独立面板紧凑配置、窗口失焦过早关闭详情的问题。最后的焦点恢复和外观刷新补丁通过全量测试与最终构建，未额外宣称完整键盘导航已通过。

原生悬停进入/离开的精确时序、跨屏摆放、Spaces、全屏、Stage Manager、Intel 运行及真实服务器并发未在本轮桌面演示中验收。Demo 已关闭；最终 Demo App 由最终通用 Release 重新生成，可用 `bash scripts/build-demo.sh` 复现构建。

## 0.2.1 — 收窄监控坞、切换提示与整窗拖动

按用户反馈将展开宽度从 360 收至 300 pt；收起从 500 × 56 收至 330 × 48 pt，主机名和 CPU/内存分两行。移除轮播进度线及其高频视图更新，保留静态序号与手动切换。对应详情的主机行左侧箭头约 220 ms 移动，详情切换约 180 ms 淡入；减少动态效果时取消箭头位移，仅短暂淡入，不添加循环动画。

监控坞、共享详情和独立浮窗使用同一 AppKit 拖动识别器，可从文字、图表、主机行和空白按住移动；超过 4 pt 才识别为拖动，普通点击延后交回原控件，输入框、滑块、下拉选择、滚动条与缩放边缘保留原生交互。鼠标滚轮不被截获。拖动监控坞暂停轮播并收起临时预览；拖动详情会保持展开，并保留本次手动位置，切换主机后重新定位。

隔离的六主机 Demo 实际原生截图显示展开 600 × 924 像素、收起 660 × 96 像素，分别对应 300 pt 和 330 × 48 pt；收起态无进度线。截图确认当前 mysql-01 行的左侧箭头与选中底色，以及详情的完整指标内容。执行过展开主机行、详情读数、独立浮窗读数及收起条的拖动操作，按钮仍可打开详情/独立显示/收起；当前桌面工具截图仅包含所选窗口，未取得屏幕原点作为拖动位移数值断言，也未对动画逐帧计时。最终复测首次打开详情正常、Esc 关闭、原生搜索框粘贴 worker 正确筛选。全部使用演示数据，不加载真实服务器或建立 SSH。

实际窗口检查发现初版 SwiftUI 过渡容器首次显示为空白，已移除该过渡容器，恢复直接安装完整 PanelView；仅后续主机切换以原生 NSView alpha 动画淡入。修复后重新打开 Demo 并检查完整详情与搜索。没有把编译通过替代这项窗口复测。

最终全量测试 **108 项、0 失败**（包含更新后的窗口尺寸策略用例）；Universal Release 与 App/helper/Widget 三 target 构建通过。日志 `.build/dock-polish-tests.log`、`.build/dock-polish-release.log`、`.build/dock-polish-xcode.log`。交付 `build/Server Monitor.app`，0.2.1（build 8），arm64 + x86_64，及 `build/ServerMonitor-0.2.1-universal.zip`；签名与归档一致性检查通过。真实服务器、多屏、原生悬停精确时序和 Intel 实机仍待验证。

## 0.2.2 — 网络／磁盘摘要、平缓切换与筛选反馈

展开宽度 268 pt，每台约 77 pt：名称/CPU/内存、所选网卡下载/上传、所选挂载点容量三行。收起为 248 × 96 pt，保留名称、手动切换、异常入口、上下行、CPU/内存/磁盘及网卡/挂载点提示；仍无轮播进度线。网络不汇总虚拟/桥接接口，磁盘表示容量而非 IO 繁忙度。离线或基础数据过期时不显示旧读数为新值；网络模块按 6 秒、容量按 90 秒及模块可用状态判断，缺失显示“—”。

选中标记改为约 380 ms 平滑移动，详情约 340 ms 溶解切换：旧卡片在底层保持不透明，新卡片叠加淡入，首次直接显示，避免原先浮层透出桌面造成闪烁。减少动态效果时使用约 120 ms 淡入。异常筛选显示勾选实色按钮“仅看异常”、持续说明和“清除”入口，搜索/筛选结果数量同步决定窗口高度。

六主机隔离 Demo 新增一条明确标为演示的 staging 异常，仅用于筛选检查，不加载真实主机或 SSH。实际截图确认展开 536 × 1200 像素（268 × 600 pt）、收起 496 × 192 像素（248 × 96 pt），上下行与 CPU/内存/磁盘均可读；异常筛选只保留 staging，并显示选中状态、说明与清除按钮，结果窗口为 536 × 532 像素（268 × 266 pt）。已检查清除恢复完整列表。

拖动改为 FloatingMonitorPanel 在窗口层区分左键点击/拖动，避免祖先识别器与 SwiftUI Button 竞争。超过 4 pt 后移动窗口，点击按原始 down/up 顺序交由 NSApplication 分发，保持正确的 currentEvent 与原生控件 tracking；原生编辑控件、滚轮和缩放边缘直接放行。收起态保留可见手柄。新增四项回归涵盖阈值、回到起点仍为拖动、结束清理、负坐标屏幕、新起点以及紧凑窗口尺寸。

**拖动验证边界：** 本轮多次通过桌面工具尝试拖动，并用 Demo 专属窗口标题暴露自身位置作对照，未取得可靠的窗口实际位移证据，因此不将真实指针拖动宣称为实测通过。最后的点击事件重放补丁经过编译与逻辑测试，未把 AX 按钮动作等同于真实鼠标序列。真实拖动、点击/菜单回归和动画逐帧时序仍需本机验证。

全量 **112 项测试、0 失败**；通用 Release 与 App/helper/Widget 三 target Xcode 构建通过。日志 `.build/dock-density-tests.log`、`.build/dock-density-release.log`、`.build/dock-density-xcode.log`。交付 `build/Server Monitor.app`，0.2.2（build 9），arm64 + x86_64，及 `build/ServerMonitor-0.2.2-universal.zip`；签名和归档一致性检查通过。

## 0.2.3 — 四列列表与对齐的精简监控条

展开列表宽 268 pt，采用服务器/网络/CPU/内存四列表头。左侧名称上、状态下，中间上传上、下载下，CPU/内存在右，磁盘容量独占这两个指标下方一行。每台约 56 pt，名称列加宽并保持相同字重，避免选中时突然截断；超长名称保留首尾。磁盘正文不显示挂载路径，完整对象仍可悬停查看，容量百分比在展开列表的条内。

收起为 **236 × 72 pt** 的独立三行布局：顶部服务器名和右上切换菜单，中间 CPU/内存/磁盘同级的占用数字，下面上传对齐 CPU、下载对齐内存，右侧温度/状态与磁盘读数右边缘对齐。标签/方向图标、数字分别共享起点，CPU 标签有独立宽度避免省略。收起态没有容量条和轮播进度线。右上菜单可直接选服务器、前后切换、展开全部和设置自动轮播，复用既有采集状态。

辅助指标只展示新鲜的 CPU 候选温度，检查基础流 6 秒及温度模块 20 秒时效、模块可用状态、传感器类型与数值有效性。无温度时回退到基础样本年龄或连接状态；已断开/连接中/基础流过期优先于温度。TimelineView 的新样本允许 2 秒时间宽限，防止刚到的样本比上一帧时间稍新时闪烁。新增六项测试覆盖正常/零度温度、非 CPU/缺失/无效传感器、旧/未授权/缺日期温度、连接与过期优先级、边界与时钟宽限。

全量 **118 项测试、0 失败**，日志 `.build/dock-table-tests.log`；Universal Release 与 App/helper/Widget 三 target Xcode 构建成功，日志 `.build/dock-table-release.log`、`.build/dock-table-xcode.log`。交付 `build/Server Monitor.app`，0.2.3（build 10），arm64 + x86_64，及 `build/ServerMonitor-0.2.3-universal.zip`；全架构 ad-hoc 签名、ZIP 完整性与成品主程序/helper/plist 一致性通过。

隔离六主机 arm64 Demo 的实际原生截图确认展开四列及更宽名称、收起为 472 × 144 像素（236 × 72 pt）、统一数字样式、上传/CPU 与下载/内存的标签及数值起点对齐、CPU 标签完整、右侧温度与磁盘右边缘对齐。最终截图展示明确 DEMO 标记与示例 CPU 温度 56°C；没有使用真实服务器数据或建立 SSH。回退显示策略由上述单元测试覆盖；真实温度采集、多屏、Intel 运行和精确交互时序仍保留既有验证边界。演示预览保留打开供用户查看。

## 0.3.0 — 完整悬停面板与单行胶囊

按用户确认的 [完整面板 v2 样张](assets/full-hover-concept-v2.png) 重排完整面板，保留既有悬停/保持/独立显示交互。CPU/内存并列，下面依次为网络共享趋势、磁盘容量/读写、容器、进程；搜索、排序和设备选择留在当前窗口。相邻 CPU/内存配对，分开排序或隐藏时遵循模块配置，新增四项对应测试。

展开监控坞宽 284 pt，左侧名称/状态，中间上传下载左右排列、下方条内磁盘百分比，右侧 CPU/内存两行。收起为 252 × 40 pt 单行胶囊，显示主机、CPU/内存整数百分比与右侧菜单，取消常驻的多行小表格与磁盘/网速。模块数据继续来自同一 HostState，不额外建立 SSH 会话。

原生 arm64 隔离 Demo 检查了完整面板、普通/满载列表与胶囊。首次满载截图发现胶囊 100% 截断，扩大固定数字槽后复查通过；最终 100.0% CPU/内存、100% 磁盘和双向 999 MB/s 均完整显示，无列宽挤动。容器搜索 redis、进程搜索 kernel 后正确过滤；Esc 清除与再按 Esc 收起搜索通过。胶囊按住拖动后演示位置标题变化，确认窗口可移动；未据此断言精确位移、跨屏或全部拖动区域。最终普通示例完整面板保留打开。Demo 明确标记，不读取真实主机配置，不建立 SSH。

最终全量 **122 项测试、0 失败**，日志 `.build/full-hover-tests.log`。Universal Release 和 App/helper/Widget 三 target Xcode 构建通过，日志 `.build/full-hover-release.log`、`.build/full-hover-xcode.log`。交付 `build/Server Monitor.app`，0.3.0（build 11），arm64 + x86_64，以及 `build/ServerMonitor-0.3.0-universal.zip`。全架构 ad-hoc 签名验证、ZIP 完整性和归档主程序/helper/plist 字节一致性通过。Widget 为编译验证；真实 App Group、Developer ID 公证、Intel 运行、多屏、精确鼠标悬停时序与真实服务器验证边界不变。

## 当前环境限制

- TCP loopback `bind(127.0.0.1, 0)` 返回 EPERM。
- 私有临时目录的 AF_UNIX socket bind 同样返回 EPERM。
- 向用户提供的私网服务器建立连接也被当前环境拒绝（EPERM）。
- 早期命令行 `--demo --snapshot …` 曾退出 -6；本轮通过桌面自动化已能运行 Demo 并查看真实窗口截图，早期失败不再代表 GUI 整体不可用。

因此仍未执行真实 SSH server/askpass IPC 往返。已完成上文列出的 Demo 窗口检查，拖动、穿透、Spaces、全屏、Stage Manager 或多屏仍待验收；未通过其他通道绕过网络限制。

## 必须在目标环境补测

- macOS 15 与当前系统的 Finder/登录启动和完整 GUI 行为。
- 用户密码、无口令密钥、加密私钥、agent、未知/变化指纹、取消、超时及实际 Keychain 授权。
- helper IPC 对端验证、退出后 SSH/master/socket/远端前台进程清理。
- Ubuntu/Debian 与 RHEL 系实际指标，设备变化、无温度、无 Docker 权限和大规模负载。
- 至少 5 台真实主机同时采集与认证排队/取消（六主机展示已用 Demo 检查）；多屏拔插、悬停时序、穿透恢复、主题、长主机名、大数值、字体和辅助功能。
- 历史图表与通知/登录项的真实桌面行为、WidgetKit 签名共享容器和正式 Developer ID 公证分发。

## 2026-11-16 Apple Watch 组件优先版本

用户确认：同时支持 Mac 共享与服务器直连；主要从表盘复杂功能和智能叠放查看，App 用于设置、主机选择与详情。

本地验证：

- `swift test --disable-sandbox --cache-path .build/cache`：125 项测试通过，0 失败。新增用例验证 LAN/HTTPS 地址限制、目录版本与边界、缺失读数及认证/只读协议。
- `python3 -m unittest discover -s watch-agent -p test_agent.py -v`：7 项测试通过，覆盖 Linux 解析、首次样本/计数器重置/网卡变更、缺失指标及 HTTP 认证路由。
- `bash scripts/build-xcode.sh`：macOS App、helper 与桌面 Widget 构建通过。
- `bash scripts/build-watch.sh`：Watch App 与 WidgetKit 扩展模拟器构建通过，arm64/x86_64。最新日志 `.build/watch-widget-build.log`。
- `WATCH_DESTINATION='generic/platform=watchOS' bash scripts/build-watch.sh`：Watch App 与组件无签名设备构建通过，arm64/arm64_32。日志 `.build/watch-widget-device-build.log`。
- 设备产物包含 `ServerMonitorWatch.app/PlugIns/ServerMonitorWatchWidget.appex`。两个 bundle 的 App Group 一致；扩展声明 `com.apple.widgetkit-extension`；App 声明 watch-only。未执行注册证书、自动创建权限或安装到设备。

已实现：圆形、矩形、行内、角落四种 accessory family；可按组件选主机、核心指标和矩形资源/网络布局；组件独立联网；20 分钟过期时间线；多来源独立偏好/缓存、共享 Keychain；组件深链到对应来源的详情；演示数据与真实组件缓存隔离。Mac 共享默认关闭、客户端数量/超时/请求大小有界；Linux 采集器支持本机反向代理或直接 TLS。

仍需实机/部署验收：当前 CoreSimulator 服务不可用，GUI 启动也超时，未能运行组件或截图验收。需在可用环境验证四种尺寸、表盘着色、超长名称、100% 读数、VoiceOver、App Group/共享 Keychain 的正式签名、Mac 局域网权限及实际网络路径、Linux 与受信任 HTTPS 部署，以及系统长期刷新行为。构建成功不等于这些能力已在真机验证。

## 2026-11-16 修复 Watch 安装启动模式冲突

用户真机安装报告 `WKWatchOnly` 与 `WKRunsIndependentlyOfCompanionApp` 同时存在导致安装拒绝。已从 `Xcode/Watch-Info.plist` 和工程生成脚本移除后者，保留 watch-only 模式。

直接使用现有 Xcode 工程完成无签名 watchOS 设备构建，未重新生成工程或覆盖签名设置。构建通过；检查产物 App 与嵌入的 Widget 扩展 Info.plist，均不再包含 `WKRunsIndependentlyOfCompanionApp`，App 的 `WKWatchOnly` 为 true。生成脚本与源 plist 也完成对应检查。日志：`.build/watch-plist-fix-build.log`。本次未操作真机安装，需用户在 Xcode 重新 Run 验证。

## 2026-11-17 Watch 精密仪表与六类组件

用户选择 A 为主、借鉴 B 的曲线和网络组织，并明确每种组件至少显示 CPU、内存、磁盘。实现新增六个独立 WidgetKit 组件入口：综合监控、资源趋势、网络监控、磁盘监控、多机总览、异常优先。原来的 `ServerMonitorWatchHost` kind 保留；新增固定样式的配置只要求选择服务器。App 列表和详情采用同一套视觉组件，增加「管理组件」预览页。

验证结果：

- 128 项 Swift 测试通过（含三项新增的多机排序、异常选择、每台可见主机独立过期时间线用例）。日志 `.build/watch-instrument-tests.log`。
- Watch App + Widget 扩展模拟器构建通过；最终无签名设备构建包含 arm64 / arm64_32。日志 `.build/watch-instrument-build.log`、`.build/watch-instrument-device-build.log`。
- 检查产物 App 和扩展的启动键，`WKRunsIndependentlyOfCompanionApp` 均不存在，App `WKWatchOnly=true`，此前安装模式冲突未回归。
- `scripts/render-watch-design.sh` 使用生产 SwiftUI 视图执行原生 ImageRenderer 导出：六类矩形 × 三种尺寸 × 正常/100%长名称高速率/离线/缺失四种状态，共 72 张；另验证 40pt 圆形 100/100/100 三项读数。
- 人工检查导出图，修复了最小尺寸底部网络裁切、100% 省略、缺失值状态主机名收缩问题；长主机名允许截断，数值保留完整。缺失值为「—」；旧快照明确标记，保留实际采样时间；曲线缺口不补零。
- 原生总览 `build/watch-design-preview/widget-gallery.png`，参考图保存在 `assets/watch/`。导出并非 ImageGen 设计样张，但也不等于实际 WidgetKit 表盘截图。

现有 CoreSimulator 服务不可用；真机 WidgetKit 全彩/着色/常亮模式、圆形与角落的系统外框、VoiceOver 与正式签名运行仍需实机复验。没有变更或重新生成现有 Xcode 签名配置，仅将共用绘制文件加入两个 target。构建遇到磁盘空间不足时清理的是项目内可重建索引/模块缓存，未删除源码、签名配置或现有安装包。

# 2026-11-17：SSH 排障终端

- 已实现：现有 v2 主机详情顶部的终端入口；独立贴边窗口；原生 NSVisualEffectView 毛玻璃；拖动与缩放；字体、清屏、复制粘贴；手动断开与重连。
- SwiftTerm v1.13.0 固定在 Vendor，MIT 许可随应用打包。OpenSSH 认证传输、私有 mux socket 和交互 PTY 与监控采集互相独立，复用已有凭据和主机信任机制。
- `swift test --disable-sandbox --cache-path .build/cache`：135 项通过，0 失败。新增测试覆盖系统 OpenSSH 实际配置、缺失 mux 时禁止直连、真实本机 PTY 输入输出与终端尺寸、备用屏幕缓冲、演示隔离及首次窗口布局不挤窄提示符。
- `scripts/build-app.sh`：当前主机架构开发包构建及本地签名检查通过。
- `scripts/build-xcode.sh`：主 App、Askpass 与 Widget 的 macOS Xcode 构建通过。可选 shader 作为文本资源打包，默认 CoreGraphics 渲染无需安装 Metal 编译工具链。
- 原生桌面检查：从监控坞打开 production-01 详情，再打开同名终端；标题栏整合、内容可读、保留原详情；操作菜单及字体调整可用。首次预览的标题栏留白和极窄布局探测导致的换行问题已修正，并有回归测试。
- 演示始终标为 `DEMO · 仅预览`，不运行本机 shell，也不连接目标主机。真实服务器认证、远端 vim/top、复杂跳板机、多屏与 Intel 实机尚未进行端到端验收；本机 PTY 测试不作为真实 SSH 成功证据。
- 本轮构建/测试日志：`.build/ssh-terminal-build.log`、`.build/ssh-terminal-xcode.log`、`.build/ssh-terminal-tests.log`。



## 2026-11-18 SSH 跳板通道预览

- 单跳复用通道、跳板/目标分开认证、监控/终端独立传输、端点信任隔离及通道配置入口已接入。
- `swift test --disable-sandbox --cache-path .build/cache`：164 项，零失败（10:38）。没有以 -G 参数检查替代真实网络验证。
- 独立开发预览包：`scripts/build-jump-preview.sh`，bundle ID `local.servermonitor.jump-preview`；正式签名、开发者账户与 App ID 未改动。
- 真实交互验证中，用户本机认证后，目标 Mac 与内网 Linux 服务器均观察到“监控中”，服务器已选择跳板通道。未读取或记录密码。
- 首轮交互发现同一记录更换实际主机时信任别名不区分地址，已在后续修正版中加入地址/端口，并增加回归；没有移除旧 known_hosts 或关闭主机密钥校验。
- 修正版为 build 24，认证提示同时消除内部哈希别名，端口显示避免数字分组。
- 补充实测：同一跳板通道关联的两台内网 Linux 服务器同时显示“监控中”；用户完成独立终端认证及命令测试后反馈“可用”。未将用户反馈冒充为自动化读取的终端输出。
- build 24 已重新构建并通过 codesign --verify --strict 与脚本语法检查；主二进制为 arm64。因为桌面自动审批额度耗尽，最后的 CUA completion_summary 未执行，亦未自动退出用户正在使用的旧预览或启动修正版。没有绕过该限制。
- 待补：build 24 重启后的真实回归、多条不同跳板同时在线、双架构 Release 和完整分发验收。网络共享节点未实现。
