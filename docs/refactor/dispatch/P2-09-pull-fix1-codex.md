# P2-09 契约 v2 · 复审修复（唯一一轮，Codex）

复审原文：`dispatch/P2-09-pull-review-codex.last.md`（REJECT：P0-1…P0-4、P1-A…P1-H）。双轨 PASS 为回归基线。
按「设计与审查纪律」：每项给出**结构性**修法（统一机制，不逐窗口加检查）。若你认为指定结构不对，先在报告写明理由并停止该项，不要另起补丁。

共同规则与省额度规则同 `dispatch/P2-09-pull-codex.md`（只读相关片段、定向测试、报告 1 页、不运行 git、不跑 test-all）。每项先写确定性 RED（屏障 / 注入），再 GREEN。

## F-Go（mesh/**、scripts/e2e/**）→ 报告 `p2-09-pull-fix1-go.md`
1. **P0-2 副作用启动统一钉住（pin）**：业务所有者提供 `Enter()/Exit()`；作废在锁内封闭后**等待在途 Enter 全部 Exit** 再锁外关闭；所有外部副作用（OpenSSH `cmd.Start`、托管 PTY 进程创建、借用 master 发命令、exec 首帧发送、SFTP 子系统启动）都在 Enter/Exit 内执行，Enter 失败即不启动；Exit 后由所有者统一终止。SSHCore 现有提交检查改用同一机制，删除重复检查。测试：检查通过后、Start 前作废 → 零进程、零命令。
2. **P0-3 账号生命周期主动作废**：netd 登录 / 登出 / 切换事件直接推进连接池账号代次并 `DisconnectAccount`，不再依赖下一次请求惰性发现；`requestAccount()` 只读当前代次。测试：已有直连终端，登出后无任何新请求 → 传输关闭；A→B→A 不遗漏。
3. **P0-4 OpenSSH 显式密码**：`authMethod=password` 时 OpenSSH 只启用 `password` 方法（`PreferredAuthentications=password`、`KbdInteractiveAuthentication=no`、`PubkeyAuthentication=no`），使「成功 ⇒ 密码被接受」由配置保证。测试：服务端允许零问题 kbd 成功时，该策略必须失败。
4. **P1-B 确认归实际供材者**：flight 记录每个被接受候选的供材 provider；`authResult` 只发给该 provider、恰好一次，与谁是 leader 无关。测试：A 发起、B 加入、A 退出、B 供密成功 → B 收到一次确认，A 零确认。
5. **P1-E 转发切换**：新规划失败 → 旧监听停止接受新入站并报错误状态，已建立流排空；跨引擎切换同样「停新入站 + 排空旧流」，不取消已有流；OpenSSH 托管转发同语义。
6. **P1-G 复用域**：ReuseDomain 由控制协议 hello 声明的客户端类型（app / cli）决定，与是否登记 provider 无关；e2e 脚本声明 cli。
7. **P1-H 资源随关闭解除登记**：channel / 流 / 连接关闭时从所有者移除；长期转发 10k 短连接后所有者持有资源数回到常数。
8. **P1-D（Go 侧）记录级退役**：新增无材料的 `POST /v1/conn/servers/{serverId}/retire`（或复用现有记录路由，需在报告说明），netd 对该记录除当前声明外的全部键执行 `Retire`（旧业务继续，禁止新借用）；WIRE / golden 同步。
9. **P1-F（Go 侧）**：托管会话「已终止」与「不存在」区分：同一 netd epoch 内被终止的会话返回 `sessionTerminated`（有界墓碑），epoch 变化后的丢失才是 `sessionNotFound`。
验收：`go vet ./...`、`go test -race ./...`、`scripts/e2e/selftest.sh`、真实 sshd 专项（含账号登出、OpenSSH 启动中作废）。

## F-Swift（Packages/SSHMonKit/**、App/**）→ 报告 `p2-09-pull-fix1-swift.md`（F-Go 完成后再做）
1. **P0-1 macOS 材料按修订不可变**：与 iOS 同构——材料按（记录, 认证修订）写入新键，不覆写旧键；配置发布引用新修订；旧修订材料仅在无快照引用后 GC。写入顺序：新材料 → 原子发布配置 → GC。删除按 UUID 覆写路径。测试：A→B 之间创建 A 快照只能读到 A；新材料写入后进程退出 → 重启仍是 A 且无孤儿可被 A 读到；并发读取。
2. **P1-A 活动登记与业务同寿**：长期业务（PTY、监控、转发）的 provider 活动登记持续到业务结束，而非打开成功即移除；resume 复用原活动 ID。测试：密码主机传输失效 → App 在 / App 重连回来两种情况下恢复都能取材一次。
3. **P1-C macOS 读取层按 recordId 匹配**：`AirTTYConnectionCredentials` 去掉 host/port/username 比较；拒读不得记为「密码缺失」。测试：别名解析后变址，目标与跳板都能静默取材。
4. **P1-D（Swift 侧）**：登记新快照时同记录旧快照立即失效；配置发布后调用 F-Go 第 8 项的 retire。测试：C1→C2 后持 C1 的新业务被拒，旧业务继续。
5. **P1-F（Swift 侧）**：只有 `sessionNotFound`（epoch 变化）才自动新建 shell；`sessionTerminated` 显示已结束，不重建。
验收：SSHMonKit 全量（最后一次）、macOS 定向、iOS runner、未接线检查；主代理随后跑双轨门禁。
