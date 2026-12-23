# NETD 单实例 · 重新设计（Claude 2026-12-23，第三轮同族问题后停下）

## 为什么停
三轮审查都在补同一类缺陷：App 依据 pid 对**不是自己拉起的进程**做身份判断或发信号，并依赖「status 失败」和「进程退出」两个事件的先后顺序。macOS 的 pid 会被复用，所以无论怎么核实，核实与发信号之间永远有窗口（复审 P0 第 1、2 条），每修一处就冒出一个新窗口。前提有问题。

## 新前提
**App 永远不按 pid 给它没有拉起的进程发信号。** 进程身份只由两种东西证明：
1. 控制 socket 上的对话：对方就是 socket 的主人；
2. App 自己拉起、并且还没回收的子进程句柄：回收之前，这个 pid 不可能被复用。

## 设计
- **唯一性**：继续由 netd 的 `flock(<state-dir>/netd.lock)` 保证（补丁 E）。锁文件里写的 pid 恢复为「仅诊断」，撤销补丁 E.1 里把它当作契约的那部分。
- **版本无关的端点（冻结）**：`GET /v1/conn/hello` 和 `POST /v1/conn/shutdown` 不受协议版本中间件约束，所有版本永远都能响应。`shutdown` 只接受本机 socket，语义是「优雅退出并释放锁」。
- **App 的 ensure（唯一入口）**：
  1. 探测 socket。如果应答 status、协议兼容、构建也是当前的，就复用。
  2. 如果应答了但不兼容或构建过旧，或者 hello 返回 `upgradeRequired(localNetd)`：通过 socket 发 `shutdown`，等锁释放（判断依据是拉起的新进程不再以 75 退出，或者旧 socket 消失），然后拉起新的。
  3. socket 没有应答：直接拉起。新进程以 75 退出，说明存在一个不应答 socket 的持锁者。这时等到截止时间，期间每次拉起最多重试一次；仍然被锁住，就显示横幅「后台服务无响应」，并提供操作「重新启动后台服务」：如果是 LaunchAgent 管理的，交给 `launchctl kickstart -k <label>`；否则提示用户在活动监视器里结束 sshmon-netd。不自动杀进程。
  4. App 自己拉起、还没回收的子进程：可以通过句柄发信号（kill 恢复路径保留）。
- **协商状态**：每次拉起新的 netd 时，重置控制客户端的协商状态（实例变了，旧的协商结果不复用）。不再在替换路径上单独调用 `renegotiateControl`。
- **受限路径**：`autoLaunch=false` 或 MAS 时，App 不发 shutdown，也不拉起，只 attach。bridge 升级只在可以拉起的模式下提供。
- **拉起上限**：每次 ensure 最多拉起 2 次。先判断额度，再执行任何停止动作，额度用完就不停止持锁者。

## 整类消失的问题
误杀进程、核实与发信号之间的窗口、exec 后身份变化、App 试锁干扰 netd 启动。

## 仍需单独处理的问题
持锁者完全不应答（通过横幅加 launchd 处理，属于少见情况）；shutdown 端点自身的鉴权（只在本机 socket 上提供，0600 权限）；跨版本冻结的两个端点今后不能再改。

---
## v2（Claude 2026-12-23，对 Codex 对抗审查逐条做适配检查后定稿，待用户拍板）

### 最终设计
1. **唯一性**：netd 在 `<state-dir>/netd.lock` 上持有 flock。新启动的 netd **在截止时间内等待拿锁**（默认 10 秒），拿到锁后才开始初始化；等满仍拿不到，就以 75 退出。这样 App 不再需要处理「旧实例正在收尾」这个窗口。
2. **身份**：只认 socket 上的对话。
   - hello 响应携带服务端 epoch（即现有的响应 `AirTTY-Instance`）和**构建身份**：netd 启动时计算自身可执行文件的 SHA256，写进 hello。
   - App 拿 hello 里的构建身份和随 App 打包的 netd 比对。删除 `NetdImageIdentity`（读进程内存映射的那套）。
3. **版本无关端点**：中间件对 hello 和 `POST /v1/shutdown`（沿用现有路由，只开在本机监听器上，保留宿主鉴权）这两个精确的方法+路径跳过版本检查。
4. **停止**：
   - 只走 `POST /v1/shutdown`，请求带上预期的服务端 epoch。netd 发现 epoch 对不上就拒绝，App 重新探测。
   - shutdown 带 `ifIdle` 语义：如果有活跃会话，netd 原子地拒绝退出，App 就进入现有的「延迟升级」流程，绝不在用户不知情时结束会话。
   - App 只对**自己拉起、尚未回收**的子进程发信号，仅限这个子进程对 socket 完全无应答时。
   - 对其他进程永远不发信号。
5. **ensure 判定**（唯一入口，每次探测都做一次新的 hello，不读协商缓存）：
   - 兼容，且构建相同 → 复用。
   - netd 一侧过旧（App 更新）→ 带 epoch 发 ifIdle shutdown，然后拉起新的。
   - App 一侧过旧 → 不替换 netd，显示横幅「请更新 AirTTY」。
   - 无应答 → 拉起。如果以 75 退出，说明存在一个不应答 socket 的持锁者：显示横幅，提供用户确认后才执行的「重启后台服务」，LaunchAgent 模式用 `kickstart -k`，否则提示用户去活动监视器处理。不会自动结束任何进程。
   - 每次 ensure 最多拉起 2 次，先检查额度再做任何停止动作。
   - `autoLaunch=false` 或 MAS 只做 attach。关闭 App 期间不拉起。
6. **崩溃恢复**：链路断开期间，由 MeshDaemonController 做有界退避 ensure（1、2、5、10、30 秒，之后每 30 秒一次，链路恢复或 App 关闭时停止）。不再只在「断开那一刻」触发一次。
7. **启动方式**：Direct 正式版优先使用 LaunchAgent（单 label、KeepAlive），detached 保留作为回退。

### 采纳
- 升级会静默结束会话（P0）→ ifIdle shutdown + 延迟升级（第 4 点）。
- 两次 75 撞上旧实例收尾 → netd 在截止时间内等锁（第 1 点）。
- 崩溃后永久离线 → 有界退避恢复（第 6 点）。
- 旧 App 降级新 netd → 区分升级方向，并在 hello 中带构建身份；同时去掉 `NetdImageIdentity`，少一个概念，也顺带解决 BACKLOG 里 MAS 读不到内存映射的问题（第 2、5 点）。
- socket 换代窗口 → shutdown 带 epoch（第 4 点）。
- 协商缓存 → 生命周期探测总做一次新的 hello（第 5 点）。
- 沿用 `POST /v1/shutdown` → 第 3 点。
- `kickstart -k` 只在用户确认后执行 → 第 5 点。

### 不采纳
- 首次从无锁的旧版本升级（P1）：项目还没有正式用户，现场的旧进程由 Claude 清理。
- 锁改为每用户一份的固定路径：生产环境只用默认 state-dir；测试需要用独立 state-dir 和真实 netd 并行运行。按目录区分是有意的设计。共享 socket 的问题已在 BACKLOG P2。
- 删除自有子进程的信号路径（以 exec 为由）：拉起的是 sshmon-netd 本身，netd 进程从不 exec 自己。Codex 举的反例来自测试夹具（perl→nc）。真实存在的「自己的 netd 卡死」场景需要这条路径。
- 旧实例在释放锁之后仍有写入：已在 BACKLOG P2。

### 实现拆分
一次重做，不在返工 2 的基础上打补丁：
- Go 侧：等锁、hello 构建身份、版本豁免、shutdown 的 epoch 与 ifIdle、契约补丁 F。
- App 侧：ensure、退避恢复、删除 `NetdLockHolder` 与 `NetdImageIdentity` 的试锁 / 发信号路径。

先由 Claude 写契约补丁 F（撤销 E.1），再交给实现方。

---
## v3（用户 2026-12-23 批准「改用 launchd 管 netd」）
App 端的 netd 生命周期改由 launchd 独占，详见 P2-11 补丁 F.1。v2 的 Go 侧设计（等锁、hello 构建身份、版本豁免、shutdown 的 epoch 和 ifIdle）保持不变。v2 中由 App 负责的拉起、75 处理、退避拉起、自有子进程信号，全部删除或替换。

---
## v4（用户 2026-12-23「按你推荐的来」）
升级由 netd 负责：netd 检测到程序文件被替换后，由 `ptyhost.SealIfIdle` 判断能否安全重启，可以就以 76 退出，由 launchd 或 App 立即重新拉起。会话未结束时，通过 `pendingRestart` 在界面上显示提示，强制重启需要用户确认后执行。见 P2-11 补丁 F.2。之后的「会话持有进程拆分」见 TASKS P3-00a：拆分后升级不再需要等待会话结束。
