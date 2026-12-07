# 定制实施方案

状态：第一版开发包已生成。Phase 1–5 源码和当前环境可执行检查已通过；Phase 6 的 61 项测试、三 target 构建、双架构 Release 开发包和签名检查已完成。GUI、真实 SSH、签名共享容器和性能矩阵仍待实测；正式 Developer ID 公证尚未完成。进度见 [README](README.md)，证据见 [VERIFICATION.md](VERIFICATION.md)。

## 1. 方案结论

| 项目 | 决定 |
| --- | --- |
| 产品主体 | 常驻悬浮面板、紧凑模式、多机监控条 |
| 系统底线 | macOS 15+；主流 Linux |
| 客户端 | SwiftUI 视图 + AppKit NSPanel 窗口管理 |
| 连接 | 系统 /usr/bin/ssh；密码和密钥均支持 |
| 服务端 | 连接期间只读采集，不安装 Agent、不部署常驻服务 |
| 认证辅助 | 随 App 分发的本地 askpass helper，密码可选保存 Keychain |
| 历史 | Mac 本地；只记录连接期间的样本 |
| 原生小组件 | WidgetKit 读取共享快照；不保证固定刷新间隔 |
| 分发 | 优先 Developer ID 签名、公证的直接下载；初版不以 Mac App Store 为目标 |

产品细节见 [PRODUCT.md](PRODUCT.md)，布局和状态规范见 [DESIGN.md](DESIGN.md)。

## 2. 逻辑结构

```text
设置 / 菜单栏 / 悬浮面板
          │
     主机与面板配置
          │
     连接管理器 ────── 认证协调器 ────── Keychain
          │                  │
    系统 OpenSSH          本地 askpass helper
          │
    Linux 只读采集会话
          │
    带时间戳的原始样本
          │
    格式解析 / 差分 / 能力与状态判断
          │
    每主机唯一指标仓库
       ┌──┼───────────────┐
    悬浮面板          本地历史        脱敏共享快照
    多机条                            │
                                 WidgetKit 扩展
```

同一主机的多个面板和小组件复用同一个指标仓库，不各自连接 SSH。

## 3. 连接与凭据

### 3.1 系统 SSH 路线

- 系统 ssh 处理 Host、Include、IdentityFile、IdentityAgent 和 ProxyJump；不自行实现不完整的 SSH config 解释器。
- 新建主机可填写地址、端口、用户名；也可选已有 Host 别名。导入不能自动执行所有配置中的 Match exec。
- 通过 Process 参数数组启动本地 ssh，不使用本地 shell 拼接执行命令。远端仍有 shell 解释，动态参数必须另行约束与引用。
- 使用 App 自有 ControlMaster/ControlPath，控制 socket 位于仅当前用户可写的私有目录；不接管终端已有 master。
- 同一 SSH 连接下可分离基础指标和较慢的容器/进程会话。慢任务不阻塞快任务，也不无限积累 channel。
- 设置连接超时、保活及应用层采集 watchdog；取消、断网、休眠、退出都要终止对应任务和自建 master。

### 3.2 密码、密钥与首次连接

- 系统 ssh 通过 SSH_ASKPASS 与 SSH_ASKPASS_REQUIRE=force 调用本地签名 helper。
- 首次认证和真正重连允许交互；不能统一启用 BatchMode=yes，否则密码和口令输入会被禁用。
- helper 通过受限本地 IPC 向主 App 请求输入；明文凭据仅在必要内存和 ssh 专用管道中传递。helper stdout 仅供 ssh 消费，不接入诊断日志。
- IPC 需要验证对端身份、认证会话绑定、单次请求、超时和取消。具体实现须通过签名原型验证，不能把普通本地 socket 当作已完成安全认证。
- 密码与密钥口令可选保存在 Keychain；配置只记录引用标识。OTP 不保存。
- 首次主机指纹需要用户确认，已有指纹变化暂停连接。不得通过关闭主机校验自动继续。
- askpass 提示是文本，不是结构化认证协议。来自跳板机、目标机、密钥口令和多轮 keyboard-interactive 的挑战不得无条件填同一个保存密码。
- 普通密码和加密私钥是首版必须通过的用例；复杂 MFA、硬件密钥及跳板机多轮挑战列为兼容验证项，未验证前不宣称完整支持。

## 4. Linux 指标与口径

| 模块 | 数据源 | 解析约束 |
| --- | --- | --- |
| 系统摘要 | /proc、/etc/os-release、uname 等可用来源 | 能力检测；不依赖安装 Python、jq 或特定监控工具 |
| CPU | /proc/stat、/proc/loadavg | 累计 tick 差分；不把负载当使用率；处理缺失字段和重启 |
| 内存 | /proc/meminfo | 默认已用 = MemTotal − MemAvailable；不可用时注明降级口径 |
| 网络 | /proc/net/dev、/sys/class/net | 累计字节差分，接口重建重置基线；不叠加物理接口和 veth/bridge |
| 磁盘容量 | 挂载信息、已有 df 等能力 | 区分挂载点、文件系统和块设备；解析路径转义和空格 |
| 磁盘 IO | /proc/diskstats、/sys/block/*/stat | 累计量差分，核对单位；设备层级避免重复叠加 |
| 温度 | hwmon name、temp*_label、temp*_input | 核对设备与标签映射，不把首个传感器硬标 CPU；按驱动定义换算 |
| 进程 | /proc/[pid]/stat、status、必要的已有系统工具 | PID+starttime 识别进程；comm 可含空格/括号；处理中途退出和权限限制 |
| 容器状态 | docker ps -a 的格式化 JSON | 状态与 stats 分开获取；停机容器仍在列表 |
| 容器资源 | docker stats 格式化 JSON，或验证后的 Engine API 通道 | Linux CLI 内存扣缓存；CPU统一整机口径；不能把累计 NET/BLOCK IO 当速率 |

首版容器重点为状态、CPU、内存。精确容器 IO 速率需要验证原始 Engine API 数据通道；不能用经过单位舍入的 CLI 字符串冒充精确字节计数。

所有样本携带主机标识、采样时间、采集耗时、模块能力与错误状态。客户端以实际采样时间间隔算速率。初始样本、计数重置、服务器重启和 Mac 唤醒均重新建立基线。

远端使用现有 shell 和系统接口，只在连接期间运行前台采集逻辑，不将它注册成服务。脚本分帧协议、最大消息大小、标准输出与错误分离必须先设计再接 UI。清理行为要实测，不能只根据 SSH 断开推断绝无残留进程。

## 5. 运行状态机

| 状态 | 界面行为 |
| --- | --- |
| 未配置 | 菜单栏引导添加第一台服务器 |
| 确认主机 / 等待认证 | 独立安全交互，不显示假数据 |
| 正在连接 | 面板显示连接进度，可取消 |
| 初次采样 | 静态读数可显示，速率显示采样中 |
| 正常 | 持续更新，记录本地历史 |
| 部分可用 | 仅缺失模块显示无权限/不可用 |
| 数据过期 | 保留最后采样时间和数值，曲线留缺口 |
| 重连中 | 有上限的退避；错误密码不反复尝试导致账号锁定 |
| 主动断开 | 停止自动重连，提供手动连接 |
| 主机密钥变化 | 暂停并要求核对，不能自动接受 |

关闭设置窗口不退出 App。明确退出后停止 SSH；原生小组件保留最后快照并标记采样时间。

## 6. Phase 0 — 文档核对与允许使用的 API

本阶段已完成资料核对；未进行实机代码验证。

### Apple 官方文档

- [Process](https://developer.apple.com/documentation/foundation/process)：executableURL、arguments、environment、standardInput/Output/Error、run()、terminate()；每个实例只能启动一次。子进程会继承父 App 沙盒，直接分发主 App 的沙盒策略不能留到最后才决定。
- [NSPanel 非激活样式](https://developer.apple.com/documentation/appkit/nswindow/stylemask-swift.struct/nonactivatingpanel)：NSPanel、NSWindow.StyleMask.nonactivatingPanel。
- [floating 层级](https://developer.apple.com/documentation/appkit/nswindow/level-swift.struct/floating)：NSWindow.Level.floating。
- [跨 Spaces](https://developer.apple.com/documentation/appkit/nswindow/collectionbehavior-swift.struct/canjoinallspaces)、[全屏辅助窗口](https://developer.apple.com/documentation/appkit/nswindow/collectionbehavior-swift.struct/fullscreenauxiliary)：canJoinAllSpaces、fullScreenAuxiliary，不代表覆盖所有系统窗口。
- [hidesOnDeactivate](https://developer.apple.com/documentation/appkit/nswindow/hidesondeactivate)：NSPanel 默认切换 App 后隐藏，常驻方案需明确处理。
- [ignoresMouseEvents](https://developer.apple.com/documentation/appkit/nswindow/ignoresmouseevents)：点击穿透。
- [NSHostingView](https://developer.apple.com/documentation/swiftui/nshostingview)：使用 init(rootView:) 装入 SwiftUI 视图，参考 Creating a hosting view。
- [MenuBarExtra](https://developer.apple.com/documentation/swiftui/menubarextra)：参考 UtilityApp 示例；菜单弹出窗口不充当常驻面板。
- [accessory](https://developer.apple.com/documentation/appkit/nsapplication/activationpolicy-swift.enum/accessory)：隐藏 Dock 的辅助应用策略。
- [SMAppService.mainApp](https://developer.apple.com/documentation/servicemanagement/smappservice/mainapp)：登录启动；实现前继续阅读注册和授权流程。
- [Keychain Services](https://developer.apple.com/documentation/security/keychain-services)：凭据持久化；具体访问控制与 helper 读取范围在认证原型中核对。
- [App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups)：参考 Access an app group’s shared container，FileManager.containerURL(forSecurityApplicationGroupIdentifier:)。
- [WidgetKit 更新](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date)：参考 Inform WidgetKit when a timeline changes，WidgetCenter.shared.reloadTimelines(ofKind:) 仅为更新请求。
- [直接分发公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)：Developer ID、Hardened Runtime、notarytool、stapling。App Sandbox 与 Hardened Runtime 分别处理。

### OpenSSH 官方手册与源码

- [ssh_config](https://man.openbsd.org/ssh_config)：Host、Include、IdentityFile、IdentityAgent、ProxyJump、ControlMaster、ControlPath、BatchMode、StrictHostKeyChecking、ConnectTimeout、ServerAliveInterval、ServerAliveCountMax。
- [ssh](https://man.openbsd.org/ssh)：ENVIRONMENT 中的 SSH_ASKPASS / SSH_ASKPASS_REQUIRE；-T、-G、-O 与远端 command 拼接规则。
- [readpass.c](https://github.com/openssh/openssh-portable/blob/master/readpass.c)：ssh_askpass()、read_passphrase()，helper 受控 stdout 管道和取消行为。
- [sshconnect2.c](https://github.com/openssh/openssh-portable/blob/master/sshconnect2.c)：userauth_passwd()、input_userauth_info_req() 的认证挑战调用位置。
- macOS 的 UseKeychain、GUI 启动后的 agent 环境要在目标 macOS 15+ 实机重核，不能仅以 OpenBSD 手册替代苹果扩展验证。

### Linux / Docker 文档

- [proc 文件系统](https://docs.kernel.org/filesystems/proc.html)：meminfo、stat 示例与权限。
- [proc_pid_stat](https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html)：comm、utime、stime、starttime、rss 字段。
- [IO stats](https://docs.kernel.org/admin-guide/iostats.html)、[block stat](https://docs.kernel.org/block/stat.html)：字段、累计计数、单位与重置。
- [网络统计](https://docs.kernel.org/networking/statistics.html)：procfs 导出字段及限制。
- [hwmon](https://docs.kernel.org/hwmon/sysfs-interface.html)：设备和传感器标签、Temperatures 单位及例外。
- [Docker stats](https://docs.docker.com/reference/cli/docker/container/stats/)：Examples、内存口径、累计 NET/BLOCK IO。
- [Docker ps](https://docs.docker.com/reference/cli/docker/container/ls/)：Formatting 中逐条 JSON 模板。
- [Docker 权限](https://docs.docker.com/engine/install/linux-postinstall/)：docker 组具有高权限，不能宣称授予普通只读权限。

## 7. Phase 1 — 可行性原型：先验证两项关键风险

执行时先从 Phase 0 对应示例和 API 复制最小模式，再逐步扩展。此阶段通过后才承诺正式技术路线。

### 实现内容

1. 无业务数据的 NSPanel：常驻、拖动、置顶、跨 Spaces、穿透恢复、多显示器位置恢复。
2. 系统 SSH + 签名 askpass helper：普通密码、无口令密钥、加密私钥、ssh-agent、取消、Keychain 可选保存。
3. 未知主机指纹与主机密钥变更；重连与错误密码停止策略。
4. 一次远程只读采集与取消清理，验证不需要远端安装工具包。

### 验证清单

- 从 Finder 和登录启动，而非仅从 Terminal 启动，验证 GUI 认证和 agent。
- macOS 15 与当前系统，普通窗口、全屏、多个 Spaces、Stage Manager、多屏拔插。
- 穿透后能从菜单栏恢复；面板不在每次刷新时抢焦点。
- 普通密码与加密私钥必须通过；未知指纹确认、变更拒绝、取消、Keychain 拒绝分别验证。
- SSH 子进程、控制 socket、远端会话均能退出；无密码落入 argv、环境、日志或临时文件。

### 防误用

不使用私有 WindowServer API，不使用 screenSaver 层级强压所有窗口；不关闭 SSH 主机校验；不以“所有认证都 BatchMode=yes”掩盖密码支持缺失。

## 8. Phase 2 — Linux 采集、口径与连接调度

### 实现内容

- 按 Linux/Docker 原始格式建立解析器、首帧/重置基线、单位换算和模块能力模型。
- 固定采集协议，限制行/帧长度；采集错误不污染数据通道。
- 基础指标、进程、容器按不同频率调度；慢采集跳过旧 tick，不排长队。
- 先 Ubuntu/Debian，再 RHEL 系环境；Docker 有/无权限、无传感器分别降级。

### 文档与验收

使用 Phase 0 的 proc、diskstats、hwmon 和 Docker Examples 作为可复制样本。测试用真实格式覆盖进程名空格/括号、PID 复用、重启、网卡/磁盘重建、缺失字段、无权限、容器停止和单位换算；在受控负载下与服务器工具交叉核对口径，不要求不同工具逐帧数字完全一致。

### 防误用

不按空格直接切 PID stat 的 comm；不把累计字节当 MB/s；不将 docker 显示单位字符串视为精确原始值；不每秒重复执行大量容量查询；不把缺失传感器显示为 0°C。

## 9. Phase 3 — 完整悬浮产品界面

### 实现内容

- 按 DESIGN.md 构建展开、紧凑、多机条；同一指标仓库驱动多视图。
- 完成 CPU、温度、内存、网络、磁盘、容器、进程模块。
- 原地服务器切换、网卡/磁盘选择、进程/容器搜索排序、模块排序隐藏。
- 完成连接中、过期、部分可用、无权限和首次使用状态。
- 菜单栏负责全局控制，设置窗口负责主机与外观；不另建全尺寸监控主页。

### 文档与验收

NSPanel/NSHostingView/MenuBarExtra 采用 Phase 0 官方模式，视觉遵循参考样稿。在真实 100% 缩放下检查长名称、大数值、增大字体、深浅色、减少动态效果、减少透明度、VoiceOver；用户在悬浮面板内完成常用查看与定位流程。

### 防误用

不以“大主窗口 + 缩小摘要浮窗”替代本产品；不在输入和选择操作中自动拖动窗口；不让隐藏模块各自重复创建 SSH 采集器。

## 10. Phase 4 — 本地历史、状态与告警

### 实现内容

- 配置、面板布局与指标历史分开保存；凭据只存 Keychain。
- 建立历史保留、降采样与容量清理；存储实现优先使用系统可用 SQLite，实施前核对所选接口文档。
- Mac 休眠、网络变化、断线重连留缺口；恢复后重建速率基线。
- 可配置连续异常阈值、恢复提示与可选系统通知，抑制重复通知。

### 文档与验收

使用 [SQLite 事务文档](https://www.sqlite.org/lang_transaction.html) 的 Transactions / Read transactions versus write transactions 模式，并在实施时继续读取所选连接接口及 Apple 通知授权文档。写入需批处理，处理单写者与 SQLITE_BUSY，不能让读图表阻塞采集。验证退出恢复、过期清理、数据库异常、服务器时间变化、断线缺口；告警只对新鲜且有效的样本计算。

### 防误用

不补造离线数据、不长期默认保存全部进程命令行、不将凭据写入历史；不将本机后台告警描述为服务器持续告警。

## 11. Phase 5 — 原生小组件

### 实现内容

- 小/中/大号组件，支持各自选择服务器；App Group 中只放脱敏快照与短曲线。
- WidgetKit 时间线与过期状态；点击到对应主机悬浮面板。
- 主 App 非沙盒直接分发、扩展容器与签名配置整体验证。

### 文档与验收

按 App Groups “Access an app group’s shared container”和 WidgetKit “Inform WidgetKit when a timeline changes”模式接入。验证 App 开/关、无快照、过期快照、多个组件、不同主机、签名安装后的共享容器权限。

### 防误用

不承诺固定分钟或秒级刷新；不在 widget 中启动 SSH、不共享私钥或密码；不能只在开发环境验证后声称正式安装可用。

## 12. Phase 6 — 全面验收与分发

### 实现内容

- 整理 Apple Silicon/Intel 构建、开发签名和正式签名、公证、staple 与直接安装包。
- 检查嵌套 helper 和 widget 扩展签名、Keychain 与 App Group 权限。
- 验证登录启动、退出清理、升级保留配置、安装与卸载说明。

### 验证矩阵

| 维度 | 必须覆盖 |
| --- | --- |
| macOS | 15 与当前系统；可用架构实机/CI 分别验证 |
| Linux | Ubuntu/Debian、RHEL 系；普通用户、无温度、无 Docker 权限 |
| SSH | 用户密码、密钥、加密私钥、agent、非标准端口、已有 Host 配置、跳板机、未知/变更指纹 |
| 稳定性 | 断网、休眠唤醒、服务器重启、采集超时、单模块失败、设备变化 |
| 悬浮 | 单/多屏、Spaces、全屏、Stage Manager、拖动、穿透恢复、窗口位置恢复 |
| 负载 | 至少 5 主机展示；千级进程/百级容器压力场景；CPU/RAM/网络开销与长时间运行记录 |
| 安全与分发 | 日志无凭据、无自动提权、密码错误停止、helper IPC、签名、公证、共享容器 |

资源预算在 Phase 1/2 实测后设定；现阶段不能宣称零开销。若默认 1 秒无法达到合理开销，优先批量采集、减少进程扫描、降低非核心模块频率，再评估实现调整。

### 防误用

不把清除 quarantine 或关闭 Gatekeeper 当正式安装流程；不使用已停止接受的 altool 公证上传；不把仅编译通过当作实机验证。

## 13. 首版完成定义

1. macOS 15+ 能通过密码或密钥连接已验证的主流 Linux，服务器无新增安装或常驻服务。
2. 默认使用悬浮面板；全部核心模块和常用排查在面板内完成，多机条与紧凑模式可用。
3. 拖动、置顶、穿透恢复和多屏位置恢复可靠，已记录全屏/Stage Manager 边界。
4. 数值口径一致，断线/无权限/无温度等状态真实，采集不会无限堆积。
5. 本地历史、可选通知和原生小组件均可用，并准确表达刷新与离线限制。
6. 正式分发包签名与公证通过；实际测试记录与性能数据随交付提供。

## 14. 当前未定项

- 正式产品名、图标与 Bundle ID；不影响前期可行性验证。
- 用户实际 Linux 发行版及版本：目前按主流环境制定兼容矩阵，接入时记录准确版本。
- 是否完整支持复杂 MFA/硬件密钥、多跳密码：需要 Phase 1 实测，不作为已完成能力。
- 正式 Developer ID 团队与签名资源：分发阶段确认，本阶段不申请或改动账号。
- 首版是否要 Podman 与精确容器 IO：目前 Docker 状态/CPU/内存优先，需扩展时增加独立验证。

用户已授权进入开发。当前源码与开发包范围已实现并完成环境允许的检查；原生 Widget 的 Team/App Group、真实 GUI / SSH / 性能矩阵和正式公证为明确剩余工作，不将代码编译通过当作这些运行能力已经验收。
