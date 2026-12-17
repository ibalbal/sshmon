# SSH Mon

> **AirTTY M0 Reboot in Progress**: This repository is transitioning from SSH Mon to **AirTTY** (provisional name). The authoritative v4.1 product and architecture plan is [docs/AIRTTY-MASTER-PLAN.md](docs/AIRTTY-MASTER-PLAN.md). Historical planning and 0.6 docs have been archived under `docs/archive/`.

原生 macOS 15+ 桌面悬浮工具，通过系统 SSH 连接 Linux，服务器无需安装 Agent。

默认使用一个监控坞管理全部服务器，展开看列表，收起自动轮播；悬停查看 CPU、温度、内存、网络、磁盘、容器和进程。需要常驻的服务器可以单独显示浮窗。设置窗口仅用于连接与外观配置。

## 当前进度

| 阶段 | 当前状态 |
| --- | --- |
| Phase 1：悬浮窗口、配置、密码/密钥认证 | 当前环境可执行的构建、测试、开发签名和静态检查通过 |
| Phase 2：持续 SSH、Linux 指标、面板绑定 | 当前环境可执行的测试、构建和静态验收通过；真实服务器待测 |
| Phase 3：统一监控坞、共享详情、可选独立浮窗 | 已实现，六主机演示版原生窗口交互检查通过；真实服务器并发待测 |
| Phase 4：本地持久历史、阈值与通知 | 已实现，SQLite、快照与告警测试通过；系统权限仍待实机验证 |
| Phase 5：原生 WidgetKit 小组件 | 已实现，三 target Xcode 构建通过；有效 Team/App Group 与系统组件库待验证 |
| Phase 6：全面目标机验收、正式分发 | 174 项测试、双架构 Release 开发包和签名检查通过；目标机与正式公证待完成 |

当前是开发版本。本轮已通过桌面自动化检查隔离演示版的监控坞、详情和设置；真实服务器连接仍受工具网络限制，采集性能、多屏和系统签名权限尚待目标机验证。具体证据见 [VERIFICATION.md](docs/archive/legacy-0.6/VERIFICATION.md)。

## 分发模式与本地构建

SSH Mon 采用清晰的跨平台分发策略（签名与双轨细节见 [Config/README.md](Config/README.md)）：

- **macOS（官网直发 Developer ID 版，默认 `SSHMON_MAS_BUILD=NO`）**：非沙盒完整版，内嵌已签名的 `Contents/Helpers/sshmon-netd`、`Contents/Helpers/SSHMonAskpass` 与进程内 Go 核心 `libSSHMonCoreMac.a`，完整支持零 SSHD 宿主 PTY（`PEER_PTY` / `PEER_SFTP`）、完整本机 macOS 指标、系统 OpenSSH（`~/.ssh/config` + `ssh-agent`）与通用二进制（`arm64` + `x86_64`）公证分发。保留 `--track mas` / `SSHMON_MAS_BUILD=YES` 作为可选 Mac App Store 沙盒构建轨道。
- **iOS（App Store 独立分发）**：独立提供 iPhone / iPad 主应用与 iOS WidgetKit 小组件（`SSHMonIOSWidget`），不包含 Apple Watch 伴侣端。

需要 Xcode 16+ / Swift 6、Go 1.25（`brew install go@1.25`；构建脚本按 `mesh/go.mod` 自动选用，见 `scripts/lib/go-toolchain.sh`） 与 macOS 15+。终端使用本地固定版本 SwiftTerm（MIT，见 `Packages/SwiftTerm/UPSTREAM.md`），构建不需要联网下载 Swift 依赖：

```sh
# 1. 本地构建 macOS 官网直发版（默认 SSHMON_MAS_BUILD=NO，当前主机架构）
./scripts/build-app.sh
open "build/SSH Mon.app"

# 2. 构建官网直发 Release 通用包（arm64 + x86_64，Hardened Runtime + 时间戳，适配 Apple 公证）
./scripts/build-universal.sh
# 产物：build/SSH Mon.app 与 build/SSH-Mon-<ver>-macOS-direct-universal.zip

# 3. 使用真实 Developer ID Application 证书签名后提交 Apple 公证与装订
xcrun notarytool submit "build/SSH-Mon-<ver>-macOS-direct-universal.zip" --keychain-profile "<PROFILE>" --wait
xcrun stapler staple "build/SSH Mon.app"

# 4. 可选：显式构建 Mac App Store 沙盒版（--track mas）或 iOS 模拟器包
./scripts/build-app.sh --track mas
./scripts/build-ios.sh
```

未配置 `Config/Local.xcconfig` 时，`./scripts/build-app.sh` 使用本地 ad-hoc 签名；配置真实 `Developer ID Application` 证书与 `DEVELOPMENT_TEAM` / `SSHMON_APP_GROUP` 后可一键产出可公证的官网直发通用包并自动嵌入原生桌面小组件。构建脚本不改 Gatekeeper 设置。

运行工程门禁、SwiftPM 单测、macOS App 单测与 iOS 构建：

```sh
./scripts/test-all.sh

# 或分别执行门禁与 SwiftPM 单测：
./scripts/check-apple-standards.sh

CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache" \
swift test --package-path Packages/SSHMonKit --disable-sandbox --cache-path "$PWD/.build/cache"
```

`--disable-sandbox` 只针对 SwiftPM 构建工具，不会赋予 App 额外系统权限。

## 使用

1. App 启动后显示统一监控坞，并在菜单栏显示图标；不再自动为每台服务器铺开浮窗。
2. 菜单栏 → 添加服务器，在“连接配置”中填写地址、端口和账号，或已有 SSH Host 别名。
3. 新建连接默认使用服务器地址、用户名和账号密码；可直接在设置页输入密码并选择“认证成功后记住密码”。私钥/Agent 仍可切换。留空密码时，使用已保存凭据或连接时的安全认证窗口。
4. 点击“添加并监控”（已有服务器为“保存并监控”，正在运行时为“保存并重连”）。首次连接需核对主机指纹；已知主机密钥变化时停止，不自动覆盖。“保存配置”会将密码暂存在本次 App 内存中，供稍后从面板/菜单栏手动开始监控时使用；退出 App 会丢弃未使用的密码。记住密码只在连接认证成功后写入钥匙串。更换主机/用户、切换设置页面或关闭设置会清空未提交的密码。密码框支持 ⌘V 与右键“粘贴”。跳板机、别名解析和多轮认证可能仍需单独输入，不向不同目标自动填入表单密码。
5. 首帧可显示内存等静态读数；CPU 和速率在获得相邻样本后显示。无权限、未安装和不可用项目有单独说明。
6. 在监控坞中悬停主机显示详情，点击主机保持详情；Esc、关闭或点击外部收起。详情内可选择网卡、挂载点、IO 设备或温度传感器，展开容器/进程进行搜索与排序。


### 统一监控坞

- 展开宽 284 pt，表头为服务器、网络、资源。左侧显示名称与状态，中间上传/下载左右并排、下面是磁盘容量条，右侧 CPU/内存上下排列。固定数值槽按 100.0% 与 999 MB/s 预留；磁盘百分比在条内，不显示根目录符号。选中标记约 380 ms 平滑移动，完整面板约 340 ms 溶解切换。
- 收起为 252 × 40 pt 的单行胶囊：状态点、服务器名、整数 CPU/内存百分比、右侧切换菜单。网络、磁盘和温度放在完整悬停面板，常驻态不显示轮播进度线。默认每 5 秒轮播，设置支持 2–60 秒、固定主机与逐台排除。
- 完整悬停面板使用单层石墨灰表面与细分隔线：CPU/内存并列，网络上下行并排与共享曲线，随后是磁盘容量/读写、容器排行和进程排行。搜索、排序、设备选择与历史仍在面板内；不增加“查看详情”的中间步骤。相邻 CPU/内存可并列，分开排序或隐藏时遵循主机模块设置。
- 悬停约 250 ms 显示同一个共享详情卡片，离开监控坞和详情约 350 ms 后收起；移入详情可继续操作。悬停、保持详情、菜单或拖动期间暂停轮播，离开后重新等待一个完整间隔。
- 详情右上角“独立显示”将该主机留在桌面；浮窗的关闭按钮将其收纳。监控坞菜单或设置可“收纳所有独立浮窗”。独立浮窗的选择和位置会保存。
- 升级后默认收纳旧版自动展开的面板，保留其外观和位置；此后明确选择“独立显示”的主机会恢复独立窗口。
- 监控坞、共享详情和独立浮窗在窗口层区分点击和拖动，超过 4 pt 移动才进入拖动。普通点击交回原控件，输入框、滑块、下拉选择、滚轮及缩放边缘保留自身交互；收起态左上角保留明确拖动手柄。拖动策略已测试，自动化工具尚未可靠验证真实指针拖动的位移。
- 异常筛选开启时显示“仅看异常”选中按钮和持续可见的筛选说明／清除入口，窗口随筛选或搜索结果数量收小。
- 网络和磁盘摘要使用详情中选定的网卡／挂载点，不汇总桥接与物理接口；离线、过期及缺失数据显示“—”，磁盘显示容量占用，不是 IO 繁忙度。
- 新增、删除及排序会更新监控坞；切换显示主机不影响其他服务器的采集。断线或过期状态不会冒充新的读数。

没有预置服务器或凭据，也不会启动时自动试连用户的 SSH 配置。配置只保存主机元数据；密码不进入命令参数、环境变量、普通配置或诊断日志。过期密码可取消“使用已保存的钥匙串凭据”后重新输入，也可删除该连接保存的凭据。

基础指标和慢指标使用独立 SSH 复用会话，避免 Docker 查询拖住 CPU/网络采集。复用通道不会再次请求登录或共享连接授权；密码认证支持系统 SSH 的标准提示与明确带目标账号/主机的普通 keyboard-interactive Password 提示，验证码等额外认证仍单独输入。连接失败时保留失败阶段与已脱敏的 SSH 错误，自动重连需要重新认证时保留上次诊断。基础数据默认约每秒更新，实际间隔取决于服务器和网络。实时模块展示最多 60 秒短曲线；本地历史由后台 SQLite 保存。

菜单栏提供逐主机开始/断开、显示/隐藏独立浮窗、收纳全部独立浮窗、恢复鼠标交互、重置全部位置和监控坞入口。配置窗口提供服务器搜索与连接状态，连接信息和认证分组对齐；高级选项默认折叠，保存/监控按钮固定在底部，并显示保存进度和完成反馈。搜索支持 Esc 清除；错误标记对应输入，连接诊断可展开和一键复制。左下角“设置”管理默认悬浮样式；点击服务器 →“悬浮面板”可关闭“使用默认面板”并单独定制。修改默认值会更新跟随默认的面板，自定义面板保持原样；重新开启默认设置会移除该主机的自定义设置。旧主机已有外观保留为自定义，位置始终按主机保存。默认样式可配置置顶、跨桌面、紧凑模式、宽度、不透明度、模块顺序和隐藏；面板与监控坞均支持深色、浅色和跟随系统。关闭设置窗口不退出；明确退出会先取消并等待自己的会话清理。全屏、Stage Manager、多屏和实际退出清理仍需目标桌面实测。

每台主机拥有独立连接、快照和曲线；监控坞、共享详情和可选独立浮窗复用这些状态，不建立额外采集连接。切换设置中的主机不会停止其他会话。认证窗口按请求先后排队，取消某台主机只清除该主机的请求。编辑主机先等待旧连接停止，再清空旧快照；删除主机先停止连接，再清理它历史上下文中的 App 钥匙串凭据。钥匙串删除失败会保留主机配置并提示重试。

每台服务器的“连接配置”→“高级选项”可单独设置“SSH 超时”，默认 30 秒，允许 5–300 秒。建连和首帧指标等待使用此值，已运行采集流的无响应容忍至少为 20 秒。旧连接自动采用 30 秒；调整超时不会清除已保存凭据。超时诊断区分建连、等待首帧和采样中断。Mac 磁盘空间不足等本地准备错误会停止重试，不再显示为需要认证。

传输错误按 1、2、4、8、16 秒进行有限重试，连续稳定采样 30 秒后重置重试预算。认证失败和主机身份错误停止自动重试；后台重连不会反复弹出密码窗口。Mac 休眠或网络不可用时暂停，唤醒或网络恢复后仅恢复此前仍希望运行的主机；手动断开不会被恢复。

## 交互式 SSH 终端

在服务器悬浮详情顶部点击终端图标，将同一个详情窗口加宽：左侧监控适当收窄（默认 320 → 240 pt），让出的宽度分配给右侧终端，并以约 0.28 秒的平滑动画展开/收起，不再增加独立终端浮窗。终端展开后，悬停其他服务器同步切换左右内容；终端持有键盘焦点时须明确点击主机才切换，避免误换命令目标。

明确打开终端后自动聚焦输入；SSH 登录成功会自动启动尚未连接的监控，无需再点击开始。监控与终端继续使用两条独立 SSH 连接。

终端采用深色原生毛玻璃、SwiftTerm 模拟器和 PTY，默认 SF Mono 13 pt、较宽松的行距及按需淡出的细滚动条。查看历史时不被新输出拉回底部，可一键返回最新；顶部提供输出查找和选区复制，支持 ⌘F、⌘+/−、⌘0 和 ⌘K。支持 ANSI、方向键、Ctrl+C、vim/top、滚屏、复制粘贴与中文输入。多行粘贴会先展示确认。右上角菜单可调整字体、清屏、断开或重新连接；收起按钮恢复窄版详情。切换主机、收起终端或关闭详情均保留已有会话和输出；只有主动断开、编辑/删除主机、删除凭据或退出 App 才回收连接。不会自动重放命令。

复用服务器配置、主机指纹和已保存的钥匙串凭据，首次或未保存认证通过既有安全窗口完成。每台主机的手动终端拥有独立连接、独立的私有 ControlMaster 和认证请求范围，不复用监控采集连接。切换到尚未打开终端的主机时，右侧显示连接入口；悬停不触发认证或建立远程连接。

仅查看外观可运行演示应用，点击任一演示主机详情中的终端图标。也可以直接打开预览：

```sh
./scripts/build-app.sh
./scripts/build-demo.sh
open 'build/SSH Mon Demo.app' --args --terminal-preview
```

演示明确标为 `DEMO · 仅预览`，无真实服务器连接，不运行本机 shell，也不执行输入。已在本机 localhost 完成真实 SSH 登录、命令输入、PTY 尺寸和自动实时监控验证。跳板机与复杂交互程序仍需目标环境验收。

共享详情在点击其他应用或切换应用时收起，SSH 会话和监控继续；拖动位置会保存，切换服务器及重开详情不再自动吸回监控条。底部的复位图标恢复自动定位，监控坞菜单可单独复位监控条。

本机 macOS 也可通过 SSH 采集基础指标：CPU、负载、内存、Swap、网络与磁盘容量。Mac 温度、进程、Docker 和磁盘 I/O 暂未支持，会显示原因。Linux 继续使用原有完整采集器，无需目标服务器安装 Agent。

## 历史、通知与启动

点击面板底部的时钟按钮，在面板内查看 CPU 与内存的 1 小时或 24 小时历史。1 小时读取细粒度样本，24 小时使用分钟摘要；网络与磁盘图仍为最近 60 秒，不跟随该历史范围。不同采集会话、缺失样本和断线之间保留缺口，不能补回 Mac 未采集的数据。

历史数据库位于 `~/Library/Application Support/SSHMon/history.sqlite3`，默认保留最近 24 小时细粒度样本及 7 天分钟摘要。删除主机移除其快照目录项，已有历史按同一保留策略到期清理；维护在 App 启动、查询或新写入时执行，App 退出期间不运行清理任务。后台写入使用有界邮箱和单个消费者；磁盘异常仅显示诊断，实时监控继续，未保存区间留空。

左下角“设置”→“运行与通知”可配置 CPU / 内存阈值、连续异常样本数和冷却时间。面板内有异常提示；只有主动开启“发送系统通知”才申请系统通知权限。恢复需连续样本低于阈值 5 个百分点。断线、过期、缺失和重复样本不累积异常计数，App 退出时不会提供服务器端持续告警。

“登录时启动”通过 `SMAppService.mainApp` 注册，界面显示实际的已启用、等待批准、未注册或错误状态；等待批准时可打开系统登录项设置。当前开发包的通知授权与登录启动仍需真实桌面验证。

每台主机另有“App 启动时恢复此主机监控”，默认关闭。开启后仅通过已经批准的钥匙串凭据或 Agent 静默连接；需要输入密码、口令或核对身份时暂停，并提示“需要认证，点击开始监控”。手动点击开始监控仍可完成正常认证。该选项与系统登录启动独立，删除主机也会删除其恢复标记。

脱敏快照默认保存于上述 App 私有目录的 `Snapshots` 子目录，约 30 秒合并写入一次；连接状态变化、删除及正常退出会及时落盘。快照只包含显示名称、时间、连接状态和指标，不包含 SSH 地址、用户名、凭据、进程或容器详情。可通过 `--shared-snapshot-directory /path/to/directory` 注入其他目录作集成验证。当前 ad-hoc 开发签名未启用有效 App Group，目录注入也不代表共享容器权限已通过。

## 原生桌面小组件

已实现真实 WidgetKit 扩展：小/中号可选择单台服务器，大号显示最多五台摘要；只读取 App Group 的脱敏快照。显示实际采样时间、超过 90 秒的过期状态、缺失值“—”和有界短曲线；点击主机仅打开现有悬浮面板，不启动 SSH 连接。App 的 WidgetKit reload 请求至少相隔 5 分钟，实际刷新由 macOS 决定。

```sh
./scripts/build-xcode.sh
```

默认只做无签名编译，生成 App、helper 和 Widget 三个 target 的真实 Xcode 工程，产物在 `.build/XcodeDerivedData`，不覆盖普通开发包。**当前未配置有效 Team/App Group，无法宣称系统小组件库和共享读取可用。** 正式启用需 App 与扩展使用同一真实团队签名及 macOS App Group；未配置时小组件显示明确说明，不访问 App 私有文件。配置方式、工程结构与目标机验收见 [Config/README.md](Config/README.md)。

## 指标边界

- CPU、进程及容器 CPU 以整机容量为口径。
- 内存优先使用 MemAvailable；旧内核估算会显示说明。内存/容量使用 KiB、MiB、GiB，网络/IO 速率使用 KB/s、MB/s。
- 网卡与块设备分别选择，不把 veth、bridge 和物理接口重复求和。
- 容量的挂载点与 IO 的块设备分别标注，不假设一一对应。
- 云机没有温度、Docker 无权限、读取进程受限时，相关模块降级；不自动提权或安装软件。
- 容器先提供 Docker 状态、CPU、内存；精确容器 IO、Podman 尚未实现。
- 断开后保留最后采样时间和快照，曲线留空档，不将缺失补成零。

## 视觉验收

```sh
"build/SSH Mon.app/Contents/MacOS/SSHMonApp" --demo
bash scripts/build-demo.sh
open "build/SSH Mon Demo.app"
```

`--demo` 与单独的 `SSH Mon Demo.app` 均使用明确标记的六台示例主机，不读取或改写真实主机配置，不建立 SSH 连接。Demo App 使用独立 bundle ID，可从 Finder 打开；其中 staging 带一条明确的模拟异常，便于预览筛选。已通过实际原生窗口检查列表、搜索、轮播、详情、独立浮窗和设置；精确悬停时序由状态机测试覆盖，尚未完成真实鼠标悬停时序及多屏验收。

## 工程结构（Apple Multiplatform Standard）

- `SSHMon.xcodeproj`：原生 Xcode 16+ 顶层多端工程（采用 `PBXFileSystemSynchronizedRootGroup` Buildable Folders 实时同步磁盘目录，零生成脚本），包含 macOS（官网直发默认 + 可选 MAS）与 iOS（独立 App Store）及其 WidgetKit 目标。
- `App/macOS`：macOS 主应用（SwiftUI `App/Scene` 生命周期 + 全量 `@Observable` 状态层），按业务域内聚划分为 `App`、`Fleet`、`MonitorPanels`、`Terminal`、`SFTP`、`Mesh`、`Settings`、`SharedUI` 与 `Resources`（`Assets.xcassets` + `Localizable.xcstrings`）。
- `App/iOS`、`App/Shared`、`App/Widgets`、`App/Helpers`：iOS 客户端（iPhone / iPad，独立 App Store 分发）、macOS / iOS WidgetKit 小组件与 `SSHMonAskpass` 认证辅助程序。
- `App/Tests/SSHMonAppTests`：macOS 宿主应用级回归与 UI 交互单元测试套件。
- `Packages/SSHMonKit`：本地模块化 Swift Package，拆分为 `SSHMonShared`（跨端快照与告警契约）、`SSHMonPersistence`（SQLite 历史与原子快照存储）、`SSHMonCore`（100% 纯跨端核心协议与指标解析）与 `SSHMonSSHMac`（macOS OpenSSH / SFTP / Mesh IPC 运行时）及对应单元测试。
- `Packages/SwiftTerm`：本地锁定的终端仿真引擎 Swift Package。
- `Config`：`Base.xcconfig`、`Local.xcconfig` 签名配置与各平台 `Info.plist` / `*.entitlements`（说明见 [Config/README.md](Config/README.md)）。
- `scripts/check-apple-standards.sh`：工程规范自动化门禁脚本（校验 Buildable Folders、资源目录、单文件行数上限与 `@Observable` 纯度）。
- [PRODUCT.md](docs/archive/legacy-0.6/PRODUCT.md)、[DESIGN.md](docs/archive/legacy-0.6/DESIGN.md)、[PLAN.md](docs/archive/legacy-0.6/PLAN.md)：历史产品、视觉与分阶段约定（已归档）。

实现依据包括 [Apple NSPanel](https://developer.apple.com/documentation/appkit/nspanel)、[OpenSSH 手册](https://man.openbsd.org/ssh) 和 [Linux proc 文档](https://docs.kernel.org/filesystems/proc.html)。

通知与登录启动依据 [Apple 通知授权](https://developer.apple.com/documentation/usernotifications/asking-permission-to-use-notifications) 和 [SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice)。

## Linux 指标可读性诊断

在正常 macOS 终端中执行 `./scripts/check-server.sh <地址> <用户名> [端口]`，由系统 SSH 提示首次主机指纹和密码。脚本只读取系统、CPU、内存、磁盘、网卡、温度、进程及 Docker，不接受密码参数、不安装远端软件；这只检查指标可读性，不能替代 App 端到端验收。

## SSH 跳板通道与运维增强（0.6.0 / build 26）

控制台侧边栏进入「网络与拓扑 → SSH 跳板通道」，新建可复用 SSH 跳板并保存，可一键测试跳板认证，或在不删除通道与绑定关系的前提下单独「清除保存的凭据…」。随后在服务器连接页「访问通道」中选择该跳板，填写目标实际内网地址、端口和用户名。监控与交互式终端分别建立独立的跳板/目标 SSH 连接并同步遵循「使用已保存的凭据」开关；密码和口令只由安全认证窗口输入，可选择保存到本机钥匙串。显式选择跳板通道失败时严格阻断，不静默回退本机直连。

0.6.0 新增关键工程与产品能力：
- **应用级独立 `known_hosts` 与一键主机指纹重置**：兼容读取 `~/.ssh/known_hosts`，新信任记录与 `sshmon-*` 跳板内网别名写入 App 私有 `known_hosts`（不污染用户全局 `~/.ssh/known_hosts`）；服务器重装系统或更换主机密钥触发 `hostKeyChanged` 时，可在服务器设置、跳板通道设置或悬浮面板内一键重置主机指纹信任并重连。
- **远端慢采集按需休眠（Slow Collector Hibernation）**：30 秒轻量的 `df -Pk` 磁盘容量采样并入基础流保持全天更新与告警；重开销的 `docker stats` 与 `/proc/[pid]/stat` 进程扫描在无详情/独立浮窗展示 12 秒后自动暂停，悬停或打开详情时基于现有 `ControlMaster` 复用连接即时唤醒，大幅降低多机后台远端与本机负载。
- **跳板与唤醒并发建连限流（`SSHHandshakeLimiter`）**：限制全局最多 3 路、单跳板通道最多 2 路并发初始握手并附带 250 ms 错峰间隔，避免笔记本唤醒或多内网主机同时重连触发堡垒机 `MaxStartups` 丢包或 Fail2Ban 封禁。
- **虚拟挂载过滤与磁盘容量告警**：自动过滤 `squashfs`、`tmpfs`、`devtmpfs`、`overlay`、`/snap/*`、`/run/*` 及容器层挂载噪音；新增磁盘容量阈值告警（默认 90%），即使当前查看 `/` 也会对 `/data` 等最高占用真实分区告警。
- **启动孤儿会话清道夫（`SSHOrphanSweeper`）**：在 `/tmp/sm-*` 写入 `owner.json`，App 启动时自动识别已崩溃旧实例残留的临时目录与孤儿 `ssh -N` 复用进程并安全清理。
- **专属应用图标、全局快捷键与脱敏配置归档**：配备定制多分辨率 `AppIcon.icns`，新增全局快捷键 `⌥⌘M`（可在「系统与工作台 → 历史与告警策略」开关）快速切换悬浮监控，支持导出/无损去重合并导入不含任何密码与令牌的 JSON 配置包。

主应用 `build/SSH Mon.app` 与 `build/SSH-Mon-0.6.1-macOS-universal.zip` 已集成全部上述能力；如需在独立配置域隔离验证，仍可执行 `bash scripts/build-jump-preview.sh` 生成 `com.sshmon.mac.jump-preview` 预览包。174 项全量 Swift 测试与 7 项 Python 测试通过。当前仅支持单跳，尚未实现网络节点共享、P2P、多级跳板链和浏览器映射；多条不同跳板同时在线与重叠内网 IP 的真实互通仍需目标网络实测，见 `experiments/SSHNetworkChannels/README.md` 与 `VERIFICATION.md`。
