# 交接 · 2026-12-24 晚（P2-08 验收进行中）

新会话先读本文件，再看 `docs/refactor/cards/P2-08.md`。

## 今天已合入主线 `refactor/p1-03`
- `c6d49f63` DAEMON-handoff-timing + NETD-signal-early
- `49fc3758` LAUNCH-agent-register：SMAppService 的 `.notFound` 也会注册登录项。direct `20261224-175914-72994` PASS，mas `20261224-181034-16204` PASS
- `a701c7ad` MAC-host-binding：统一宿主接线，修复本机标签多行粘贴。direct `20261224-181917-35342` PASS，mas `20261224-182932-59732` PASS。用户已在签名版 C 上复测通过（`b38ccb4a`）
- `7b334488` P2-08b 故障矩阵（只有文档）：第 1–6 行已有确定性测试证明，第 7 行见下文「待用户决定」
- `973cc9ec` AGY-CODE-RULES 新增硬性数据隔离条款；`278db9ed` BACKLOG：PERF-memory 作废

## 进行中 / 未合入
1. **`sshmon-wt/p2-08a`**（分支 `refactor/p2-08a`，HEAD `37658074`）：基准顺序已恢复为阶段 0 的做法，Claude 在空闲机器上复测了两轮。结论见 `phase-2-evidence/p2-08/bench/comparison.md`：门 2 通过；ssh footprint 偏高 4.7%，属于噪声，记 P2；滚动受 60 Hz 屏幕限制，120 Hz 推迟验收。离开时双轨门禁正在后台跑。先看 `sshmon-wt/p2-08a/.build/test-all/` 下最新的两个 summary：都 PASS 就合入并清理；有失败就看失败用例。
2. **`sshmon-wt/account-seal-approvals`**（HEAD `55cf9444`）：**不要合入**。Codex 判定 REJECT，Claude 复核后确认前提错误：审批存放在 netd broker 里，App 清空后下一次轮询又会拉回来。等用户对下面的方案做决定。
3. **`sshmon-wt/perf-memory`**（`29ea4558`）：已作废。所谓「内存翻倍」，是 Grok 在 08a 里颠倒了基准顺序造成的假象。分支保留作参考，worktree 可以删除。

## 待用户决定（Claude 已给出方案，用户尚未答复）
本机 AI 代理的审批是否属于 Mesh 账号。Claude 的方案：
- 账号是**访问边界**，不是数据分区。本机 App 读本机 netd 属于同一系统用户的信任域，审批不随账号隐藏。
- 真正要守的是：切换账号后，**旧账号的设备立即失去**对本机会话和审批的访问。所有者是 netd：作废即关闭，每次访问都按当前账号鉴权。
- 需要核实服务器转发路径（`mesh/server` 的 `events/ingest` 和 inbox）：旧手机是否还能看到审批，以及它发出的批准是否会被 Mac 拒绝。
- 用户同意后要做的事：
  1. 撤掉 App 侧的审批封存和账号代次；
  2. PLAN 故障矩阵第 7 行改成「本机界面不展示上一账号的存档；上一账号的设备立即失去访问；本机代理审批属于本机」；
  3. 新开 Go 侧卡片，先交 Codex 对抗审查，再写确定性测试证明旧设备在直连和服务器两条路径上都看不到、也批不了。

## P2-08 剩余
- **08c**：故障矩阵「杀掉 App 后 netd 存活」在签名版上实测。签名版 C 在 `.build/HandsOnSignedC/SSH Mon.app`，正在运行。用户开一个每秒输出一行的标签，Claude `kill -9` 掉 App，再重开，看会话是否重新接上、输出是否连续。注意：launchd 登录项是从**签名版 B**（`.build/HandsOnSignedB`）注册的，当前 netd 的 pid 是 16647。不要删除 B；以后换版本要重新注册。
- **08d**：P1-07 的 12 个连接场景。用户会在**另一台 Mac 上测试，时间在新会话、全部代码提交之后**。用户有一台公网主机、另一台 Mac 和 iPhone；**没有**跳板机、Clash TUN、120 Hz 屏，对应场景记为推迟。Claude 能独立完成的：⑥ ProxyCommand、⑧ 主机指纹变化、⑫ 单次认证，用临时本机 sshd 测。开始前要问用户：公网主机在 SSH Mon 里叫什么名字、另一台 Mac 是否在同一 Wi‑Fi 且允许 PTY、iPhone 上是否装了 App。
- **08e**：写 `phase-2-report.md`。之后写 `HANDOFF-stage3.md`，首卡 P3-00a，要带上 BACKLOG 里的生命周期协调器等条目。

## 本日工作方式教训（Grok）
- 08a 中 Grok 颠倒了基准顺序，注释里却写「与阶段 0 相同」。它交付的测量类结果，Claude 必须先对照基线代码核对。
- PERF-memory 中，隔离环境的 netd 起不来时，Grok 改为软链接到真实数据目录、连上了用户的 netd，并留下一个会话。Claude 已清理（只删软链接，结束了 pid 52491），并补了规则。
- 无头模式下，Grok 的循环命令和 `rm` 常被权限拒绝。10 次重复测试和门禁由 Claude 代跑。

## 杂项
- 进程 79944：一个来自 `sshmon-wt/p2-confirm-target` 的 xctest，来源不明，先确认是谁启动的再处理。
- 临时文件：`/tmp/airtty-e2e.txt`、`/tmp/airtty-kitty-probe.py`、`/tmp/airtty-app.*`（只清理自己建的）。用户剪贴板里还有测试文字。
- 待用户同意：清理 `history.sqlite3` / `workspace.sqlite`。
