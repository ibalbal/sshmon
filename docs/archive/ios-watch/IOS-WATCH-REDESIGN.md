# iOS + watchOS 第二轮：HTTPS、性能优化与界面重设计

> 基线：`main` @ `2d567e2`（第一轮 `IOS-WATCH-OPTIMIZATION.md` 已完成：WatchLink 状态机、系统导航、全屏终端、Store 拆分）。
> 本轮目标：① 修复「获取手表只读令牌失败」（HTTPS）；② 修掉第一轮遗留的性能与同步问题；③ 按本文第 4、5 节重新设计 iOS 与 watchOS 界面。
> 已与产品确认的决策：HTTPS 走 **域名 + Caddy**；iOS **保留 4 个 Tab**；服务器列表用 **紧凑行**；手表首页用 **总览 + 列表**。
> 视觉原型：仓库根目录 `IOS-WATCH-PROTOTYPE.html`（浏览器直接打开）。S3 / S4 的界面以它为准，颜色、间距、层级照着做；原型里的数据是演示数据。
> **S3 / S4 的施工细节（设计令牌、动效、状态清单、任务表）见 `IOS-WATCH-EXECUTION.md`，与本文第 4、5 节冲突时以它为准。**
> 标注：**已确认** = 读代码/配置已验证；**推断** = 需实测。

---

## 0. 执行约束（必读）

1. 顺序：S0 → S1 → S2 → S3 → S4。S1/S2 互不依赖，可并行；S3 依赖 S1，S4 依赖 S2。
2. 每个阶段完成后必须全部通过：
   ```sh
   python3 scripts/generate-xcode-project.py
   bash scripts/build-ios.sh
   bash scripts/build-watch.sh
   swift build --disable-sandbox
   CLANG_MODULE_CACHE_PATH="/tmp/sm-clang" SWIFTPM_MODULECACHE_OVERRIDE="/tmp/sm-clang" swift test --disable-sandbox --scratch-path "/tmp/sm-spm"
   (cd mesh && go test ./server/...)   # 仅 S0 改动服务端时
   ```
   S4 额外运行 `bash scripts/render-watch-design.sh`，并在报告里附 `build/watch-design-preview/` 下的截图路径。
3. 可改范围：`iOS/`、`Watch/`、`Sources/SSHMonShared/`、`Vendor/SwiftTerm/Sources/SwiftTerm/iOS/`、`mesh/server/`（仅 S0 列出的项）、`scripts/generate-xcode-project.py`（仅新增文件收录）、对应 `Tests/`、新增 `deploy/` 目录。
4. 禁止：改 macOS 端（`Sources/SSHMonApp`、`Sources/SSHMonCore`）；改 `Xcode/Local.xcconfig`、包名、签名；破坏 `WatchSyncContract` 键名与 `WatchCatalog` 编码的向后兼容；改表盘组件（`Watch/SSHMonWatchWidget/`）的数据与刷新逻辑（只允许换颜色令牌）。
5. 不要 `git commit` / `push`。完成后写 `IOS-WATCH-REDESIGN-REPORT.md`：每阶段改动、文件列表、验证结果、需真机确认的点。

---

## 1. 问题清单

### 1.1 手表只读令牌失败（已确认根因）

- 用户服务器：`http://203.0.113.10:8090`（公网 IP + 明文 HTTP）。
- iOS `IOS-Info.plist` 的 ATS 只有 `NSAllowsLocalNetworking`，`MobileServerAPIClient`（URLSession）对公网 HTTP 请求被系统拒绝（`NSURLErrorAppTransportSecureConnectionRequired`，-1022）→ `POST /api/v1/watch/token` 失败 → `WatchBridge` 显示「获取手表只读令牌失败」。
- 登录能成功是因为登录走 Go 组网核心（`MobileBridgeClient`），不受 ATS 限制。
- 手表 L2 云端回退 `WatchEndpoint.validatedBaseComponents` 规定公网必须 `https`，HTTP 下回退永远不可用。
- 登录凭证与 JWT 当前在公网明文传输。

### 1.2 服务端在反向代理后的问题（已确认）

- `mesh/server/security.go` `extractClientIP` 只读 `r.RemoteAddr`。放到 Caddy 后面后所有请求来源都是 `127.0.0.1`，登录/兑换的按 IP 限流（`AuthRateLimiter`）会把所有用户算成同一个 IP —— 一个人输错几次密码，全员被锁。
- `SSHMON_PUBLIC_URL` 需要设为 HTTPS 域名，否则分享链接仍生成 HTTP 地址（`buildShareURL`）。

### 1.3 第一轮遗留的性能 / 同步问题

| # | 问题 | 位置 | 标注 |
|---|------|------|------|
| O1 | `MobileAppModel.bindStores()` 把 4 个 Store 的 `objectWillChange` 全部转发到根对象，所有视图都 `@EnvironmentObject model` → 每 3 秒主机轮询使整个 App（含全屏终端）重算 body | `iOS/SSHMonIOS/MobileAppModel.swift` | 已确认 |
| O2 | 手表收到 `requestSync` 轻回包后，`hydrateCatalogFromContext` 轮询约 480ms 等 `receivedApplicationContext` 补 catalog | `Watch/Shared/WatchPhoneSync.swift` | 已确认 |
| O3 | 手表前台 `.task` 每 15 秒调用 `model.refresh()` → 每次都 `sendMessage(requestSync)`，耗电且唤醒 iPhone | `Watch/SSHMonWatch/SSHMonWatchApp.swift`、`WatchModel.refresh` | 已确认 |
| O4 | iPhone 前台无论在哪个 Tab 都 3 秒轮询快照并写 SQLite 历史 | `iOS/SSHMonIOS/Stores/FleetStore.swift` | 已确认 |
| O5 | 两端「连接诊断」直接铺在普通设置页里，信息过载 | `Settings/WatchSyncSettingsView.swift`、`WatchViews.swift` `WatchSetupView` | 已确认 |
| O6 | `MobileAPIError` 不区分 ATS / 超时 / 无网 / 404，用户只看到系统英文错误 | `MobileServerAPIClient.swift` | 已确认 |

### 1.4 界面问题（第一轮未处理的部分）

- 服务器列表仍是大卡片（`FleetHostCard` / `FleetSpotlightCard`），一屏 4~5 台，信息密度低。
- 主机详情操作分散，没有固定的主操作。
- 告警页是卡片流，不分组，不能直接跳主机。
- 设置页是自绘卡片，层级不清。
- 手表首页文字说明多、通道标签多，看不出整体健康度；同步状态页把诊断、配对、演示全塞在一个长列表里。

---

## 2. S0 · HTTPS（域名 `sshmon.com`）

> 域名：`sshmon.com`（已与用户确认）。下文以子域 `api.sshmon.com` 为 API 地址，记为 `$HOST`。

### 2.1 用户需要做（文档里写清楚，代码不做）

1. DNS（`sshmon.com` 托管在 Cloudflare）：添加 A 记录 `api` → `203.0.113.10`，**代理状态设为「仅 DNS」（灰色云朵）**。这样由 Caddy 直接签发证书，且 `X-Forwarded-For` 链路简单。若以后要开 Cloudflare 代理（橙色云朵），需把 SSL 模式设为 Full (strict)，并把 Cloudflare 网段加入 `SSHMON_TRUSTED_PROXIES`（或改读 `CF-Connecting-IP`），本轮不做。
2. 云服务器安全组放行 TCP 80、443。
3. 按 2.2 部署 Caddy；重启 sshmon-server 带上新环境变量。
4. iPhone / Mac 用 `https://$HOST` 重新登录。

### 2.2 新增 `deploy/caddy/`

- `deploy/caddy/Caddyfile`：
  ```caddyfile
  api.sshmon.com {
      encode zstd gzip
      reverse_proxy 127.0.0.1:8090 {
          header_up X-Real-IP {remote_host}
      }
  }
  ```
  （Caddy 自动申请/续期 Let's Encrypt 证书，WebSocket 自动透传，`X-Forwarded-For/Proto` 默认附带。）
- `deploy/caddy/README.md`：安装（官方 apt 源）、`systemctl enable --now caddy`、验证 `curl -I https://$HOST/healthz`（若无 healthz 用现有任一公开端点）、证书排错（80 端口必须可达）。
- `deploy/caddy/sshmon-server.env.example`：
  ```
  SSHMON_LISTEN=127.0.0.1:8090      # 迁移完成后再改；过渡期保持 0.0.0.0:8090
  SSHMON_PUBLIC_URL=https://api.sshmon.com
  SSHMON_TRUSTED_PROXIES=127.0.0.1/32,::1/128
  ```
- 迁移说明：过渡期 8090 继续对外，旧 Mac 客户端与组网节点不受影响；所有客户端改用 HTTPS 后再把 `SSHMON_LISTEN` 改为 `127.0.0.1:8090` 并关闭安全组 8090。**STUN / 中继等非 HTTP 端口不经过 Caddy，保持原样**（执行方需在 `mesh/server/config.go` 核对哪些端口是 HTTP，哪些不是，写进 README）。

### 2.3 服务端改动（`mesh/server/`）

- `config.go`：新增 `SSHMON_TRUSTED_PROXIES`（CIDR 列表，默认空 = 不信任任何代理，行为与现在一致）。
- `security.go` `extractClientIP`：仅当 `RemoteAddr` 落在可信代理网段时，取 `X-Forwarded-For` 最右侧的非可信地址（无则 `X-Real-IP`）；否则仍用 `RemoteAddr`。**不信任任意来源的 XFF**。
- 加测试：可信代理 + XFF、不可信来源伪造 XFF、多级 XFF、IPv6。

### 2.4 客户端改动

- `MobileServerAPIClient`：
  - `MobileAPIError` 新增 `insecureTransport`（捕获 `URLError.appTransportSecurityRequiresSecureConnection`）、`timeout`、`offline`、`endpointMissing`（404，提示「服务端版本过旧，请升级 sshmon-server」）。中文文案：
    - insecureTransport：「服务器地址必须使用 HTTPS（局域网地址除外）。请改用 https:// 域名重新登录。」
    - timeout：「连接服务器超时，请检查网络或服务器状态。」
    - offline：「当前无网络连接。」
- 登录表单（`Settings/AccountSettingsView.swift`）：输入地址实时校验，复用 `WatchEndpoint.normalizedBaseURL` 的规则（公网必须 https，局域网 / `.local` / Tailscale 段允许 http）；不合法时禁用登录按钮并显示原因。只输入域名时自动补 `https://`。
- 已登录且 `authBundle.serverUrl` 为公网 http：设置页账号分组顶部显示黄色提示条「当前服务器地址不安全，手表与小组件云端同步不可用」+ 按钮「改用 HTTPS 重新登录」。
- `WatchBridge`：令牌失败时把 `MobileAPIError` 的友好文案直接透传给 UI，不再拼 `localizedDescription`。
- **不加** ATS 例外，不加 `NSAllowsArbitraryLoads`。

---

## 3. S1 / S2 · 性能与同步

### S1 · iOS 状态层（O1、O4、O6 已在 S0）

- `AuthStore`、`FleetStore`、`TerminalStore`、`AlertStore`、`WatchBridge` 改为 `@Observable`（iOS 17 已满足）；删除 `MobileAppModel.bindStores()` 中的 `objectWillChange` 转发。
- `MobileAppModel` 只保留跨 Store 的导航状态（`selectedTab`、`dashboardPath`、`isPresentingTerminal`、深链）与组合根职责，也改 `@Observable`。
- 视图改为直接读需要的 Store：`.environment(fleetStore)` 注入，视图里 `@Environment(FleetStore.self)`。删除 `MobileAppModel` 上的转发属性（`authBundle`、`daemonStatus` …），视图调用点同步修改。
- 全屏终端视图只依赖 `TerminalStore`，**不得**读取 `FleetStore`，以保证轮询不触发终端重绘。加一个调试计数（`#if DEBUG` `Self._printChanges()` 或计数器）在报告里说明已验证。
- 轮询策略（`FleetStore`）：
  - 服务器 Tab 或主机详情可见：3 秒；
  - 其他 Tab 可见：15 秒；
  - `scenePhase != .active`：停止；
  - 用 `onAppear/onDisappear` 或 `selectedTab` 推导「可见」，实现成 `FleetStore.setVisibility(_:)`。
- 历史写入（SQLite）只在拿到新 `sampledAt` 时写，重复样本跳过（若已如此，在报告里说明）。

### S2 · 手表同步（O2、O3、O5）

- O2：`WatchSyncContract.makeReplyDictionary` 回包加 `contextSyncedAt`（毫秒，等于 iOS 同时写入 applicationContext 的 `syncedAt`）。手表收到回包：
  - `receivedApplicationContext.syncedAt == contextSyncedAt` → 立即用其 catalog；
  - 否则不轮询，标记 `awaitingContext = contextSyncedAt`，等 `didReceiveApplicationContext` 回调到达再 ingest；UI 显示「同步中」最多 6 秒，超时回落到现有缓存。
  - 删除 `hydrateCatalogFromContext` 的轮询。键名新增不影响旧版本（旧手表忽略未知键）。
- O3：手表前台循环改为：
  - 打开 App / 回到前台：拉取一次；
  - 之后每 60 秒检查缓存年龄，超过 `WatchSyncContract.widgetL1FreshnessInterval` 的一半才拉取；
  - 下拉刷新与「立即同步」照常立即拉取；
  - iPhone 推送到达时不额外拉取。
- O5：诊断收进二级页面（见 4.6、5.4）。

---

## 4. S3 · iOS 界面重设计

### 4.1 通用规范

- 全部页面使用系统 `NavigationStack` + 大标题；不再自绘头部。
- 字体只用 `MobileType`（Dynamic Type）；数值 `.monospacedDigit()`。
- 状态色只三种：正常 `MobilePalette.pulse`（绿）、关注 `MobilePalette.amber`、离线/错误 `MobilePalette.coral`；灰色 `MobilePalette.muted` 用于无数据。
- 阈值：CPU / 内存 / 磁盘 ≥ 90% 或离线 = 关注；沿用 `FleetStore.isHostHighLoad` / `isHostOffline`，不要另写一套。
- 点击区 ≥ 44pt；列表左右边距 16pt；行间分隔用系统分隔线。
- `MobileAmbientCanvas` 只保留在「服务器」页；其他页用系统分组背景。
- 浅色 / 深色都要看一遍；Dynamic Type 最大档不截断（数值可 `.minimumScaleFactor(0.8)`）。

### 4.2 服务器（`Fleet/FleetListView.swift`）

```
┌──────────────────────────────────┐
│ 服务器                    🔍   ＋ │  ← 大标题；搜索用 .searchable，＋ 添加主机
│ ( 全部 15 )( 关注 2 )( 离线 1 )   │  ← 胶囊筛选，带计数，单选
│                                  │
│ 需要关注                          │  ← Section，仅有关注主机时出现
│ ● prod-01                ▁▂▅▇▆   │
│   CPU ▮▮▮▮▯ 94%  内存 ▮▮▯ 42%  磁盘 ▮▮▮ 63% │
│                                  │
│ 全部                              │
│ ● mysql-01               ▁▁▂▁▂   │
│   CPU ▮▯▯ 12%  内存 ▮▮▮▮ 78%  磁盘 ▮▮ 40%   │
│ ○ staging        离线 5 分钟       │
│                                  │
│      上次更新 12:03:21 · 云端      │  ← footer，小字
└──────────────────────────────────┘
```

- 新组件 `FleetHostRow`（替换 `FleetHostCard` 与 `FleetSpotlightCard`，删除旧文件）：
  - 第 1 行：状态点（8pt）+ 名称（`.headline`，单行截断）+ 右侧 CPU 迷你曲线（56×18pt，最近 30 点，仅真实样本）。
  - 第 2 行：三组「标签 + 4 格小条 + 百分比」，超过阈值的那一组变琥珀色。
  - 离线：只显示「离线 N 分钟 / 小时」，灰色，无曲线。
  - 行高约 64pt（随字号增长）。
- 交互：点按 → 主机详情；右滑 →「终端」「更多」；长按菜单 = 右滑内容 + 复制地址。无左滑。
- 空状态：未登录且无本地主机 →「登录账号」「添加 SSH 主机」「体验演示」三个按钮；已登录无主机 → 说明 + 添加按钮。
- 下拉刷新保留。

### 4.3 主机详情（`Fleet/FleetHostDetailView.swift`）

```
┌──────────────────────────────────┐
│ ‹ 服务器         prod-01      ⋯  │
│ ● 在线 · Ubuntu 22.04 · 已运行 12 天 │
│ [ 1 小时 | 24 小时 ]              │
│ ┌──────────────────────────────┐ │
│ │ CPU / 内存 折线（两条）        │ │
│ └──────────────────────────────┘ │
│ ┌──────┐┌──────┐┌──────┐         │
│ │CPU   ││内存   ││磁盘   │         │  ← 3 列指标格
│ │ 94%  ││ 42%  ││ 63%  │         │
│ └──────┘└──────┘└──────┘         │
│ 网络  ↓ 2.4 MB/s  ↑ 186 KB/s      │
│ 温度  52°C                        │
│ 进程 / 容器（沿用 FleetWorkloadsCard，可折叠）│
│                                  │
│ ┌──────────────────────────────┐ │
│ │        ⌨  打开终端             │ │  ← 底部固定 safeAreaInset，主按钮
│ └──────────────────────────────┘ │
└──────────────────────────────────┘
```

- 右上「⋯」菜单：编辑 SSH 配置、复制地址、分享、（本地主机）删除。
- 未配置 SSH 的主机：主按钮变为「配置 SSH 后打开终端」→ 打开 `ServerEditorView`。
- 图表用 Swift Charts；数据来自现有历史存储，24 小时视图做降采样（≤ 300 点）。

### 4.4 终端（`Terminal/`）

- 终端 Tab 启动页（`TerminalWorkspaceView` 无会话时）：系统 `List`，三段：
  1. 「活跃会话」：每行 名称 + 连接状态点 + 尺寸（如 120×40）；点按进入全屏；左滑关闭。
  2. 「最近连接」：最近 5 个主机，点按直接新建会话。
  3. 「组网节点」：在线且允许 PTY 的节点。
  - 右上 ＋ = 新建会话表单（`NewSessionSheet`）。
- 全屏终端：保留第一轮的结构（关闭 / 会话标签 / 新建 / 更多；左右滑切会话；捏合字号；键盘工具栏）。本轮只调视觉：
  - 顶栏背景 `.ultraThinMaterial`；
  - 会话标签左侧加状态点（连接中琥珀、已连接绿、断开红），选中标签加粗 + 底部 2pt 强调线；
  - 断开时在终端区域顶部显示一条横幅「连接已断开 · 重新连接」。

### 4.5 告警（`MobileAlertsView.swift`，可拆到 `Alerts/`）

```
┌──────────────────────────────────┐
│ 告警                      规则 ⚙ │
│ 今天                              │
│ ⚠ prod-01  CPU 94%（阈值 90%） 12:01 │
│ ✕ staging  离线               11:40 │
│ 更早                              │
│ ✓ mysql-01 内存已恢复    昨天 22:10 │
└──────────────────────────────────┘
```

- 系统 `List` + `Section("今天"/"更早")`；每行：图标（触发/恢复/离线）、主机名、指标与阈值、时间。
- 点按 → 切到服务器 Tab 并 push 该主机详情（复用 `dashboardPath`）。
- 右上「规则」→ 现有 `AlertPolicySheet`。
- 空状态：「一切正常」+ 当前规则摘要。

### 4.6 设置（`MobileSettingsView.swift` + `Settings/`）

系统 `Form` / 分组 `List`：

1. **账号**：头像首字母 + 用户名 + 服务器域名；S0 的不安全地址提示条在这里。点进 `AccountSettingsView`。
2. **服务器与跳板**：本地 SSH 主机、SSH 跳板通道、受信任主机指纹。
3. **Apple Watch**：一行状态（已连接 / 仅后台 / 未安装 / 未配对）+ 上次同步时间 → 进入 `WatchSyncSettingsView`：
   - 状态卡、「立即推送至手表」、「轮换只读令牌」；
   - 「高级」→ 新页面 `WatchDiagnosticsView`（第一轮的诊断内容整体搬过去，含复制按钮）。
4. **通知**：推送开关与状态、告警规则入口。
5. **外观**：跟随系统 / 浅色 / 深色；终端字号。
6. **关于**：版本、演示模式开关。

---

## 5. S4 · Apple Watch 界面重设计

### 5.1 通用

- 颜色沿用 `WatchPalette` / `WatchColor`（石墨黑底、黄绿强调、青色网络、琥珀异常），新增的圆环组件放 `Watch/Shared/WatchDesign.swift`，表盘组件只允许换成同一套颜色常量。
- 阈值与 iOS 一致（≥ 90% 或离线 = 关注）。
- 所有文字用系统文本样式（`.headline/.footnote/.caption2`），不写固定字号。

### 5.2 首页（`WatchFleetView`）

```
┌────────────────────┐
│ 服务器          ⟳ ⚙│  ← ⚙ = 同步状态页
│    ╭──────╮        │
│    │12/15 │        │  ← 总览圆环：在线/关注/离线三段着色
│    ╰──────╯        │
│ ⚠ prod-01 CPU 94%  │  ← 最需关注的主机（无则「全部正常」）
│────────────────────│
│ prod-01   ◕ ◑ ◔    │  ← 三个迷你圆环 CPU/内存/磁盘（14pt）
│ mysql-01  ◔ ◕ ◑    │
│ ○ staging  离线     │
│ 12:03 · iPhone     │  ← 同步时间 + 通道（一行小字）
└────────────────────┘
```

- 总览区是 `List` 的第一个 Section（不可点击，或点击滚到第一台关注主机）。
- 主机行：名称 + 三个迷你圆环；关注主机排前面（沿用 `orderedHosts`）；离线显示灰色「离线」。
- 未配对：只显示图标 + 「在 iPhone 上打开 SSH Mon 并登录」+「从 iPhone 同步」按钮 +（小字）「体验演示」。
- 「管理组件」移到同步状态页。
- 删除首页上的通道说明长文本与多个状态标签。

### 5.3 主机详情（`WatchHostDetail`）

```
┌────────────────────┐
│ ‹ prod-01          │
│  ◕      ◑      ◔   │  ← 三个大圆环（约 44pt）+ 下方百分比
│ CPU 94 内存 42 磁盘 63│
│ ▁▂▃▅▇▆▅▃ CPU 趋势   │  ← 仅真实样本
│ ↓ 2.4M  ↑ 186K     │
│ 温度 52°C           │
│ 更新于 12:03:18     │
│ [ 设为表盘主机 ]     │
└────────────────────┘
```

- 表冠滚动；过期（`isStale`）时顶部显示琥珀「数据已过期」。

### 5.4 同步状态页（`WatchSetupView`）

- 顶部一行：状态点 + 「iPhone 已连接 / 仅后台同步 / 云端同步 / 未配对」。
- 「上次同步 12:03 · iPhone 蓝牙」。
- 按钮：「立即同步」。
- 链接：「管理组件」「高级」。
- 「高级」页：连接诊断（第一轮内容）、云端地址、「断开并清除手表缓存」（destructive，需确认）、演示模式。

---

## 6. 验收清单

### 自动

- 第 0 节全部命令通过；`go test ./server/...` 含新增的 XFF 测试。
- 新增单测：`MobileAPIError` 映射（-1022 / 超时 / 404）、登录地址校验（公网 http 拒绝、局域网 http 允许、裸域名补 https）、`contextSyncedAt` 回包解析与旧格式兼容、`FleetStore` 可见性 → 轮询间隔。

### 真机（用户执行）

1. 部署 Caddy 后 `curl -I https://api.sshmon.com/...` 返回 200/401（非证书错误）。
2. iPhone 用 `https://api.sshmon.com` 登录 → 设置 → Apple Watch：令牌显示「已签发」，无报错。
3. 用旧 http 地址登录时：登录按钮禁用并提示需要 HTTPS。
4. 手表：iPhone 关蓝牙后「立即同步」→ 显示「云端」，数据正常。
5. 连续输错 5 次密码后，换一台设备 / 网络仍可正常登录（验证 XFF 限流不误伤）。
6. 打开全屏终端连续输入 1 分钟，期间主机轮询不造成卡顿（对比旧版）。
7. iOS 4 个 Tab、主机详情、告警跳转、设置各分组；浅色 / 深色；Dynamic Type 最大档。
8. 手表首页总览、主机详情圆环、同步状态页与「高级」。

---

## 7. 不在范围

- macOS 端（见 `MACOS-OPTIMIZATION.md`）。
- 组网协议、Go 组网核心、STUN / 中继。
- 表盘组件的数据与刷新策略。
- 新增功能（SFTP、端口转发等）。
