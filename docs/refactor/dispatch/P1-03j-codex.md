你是 Codex，执行 AirTTY 重构任务 **P1-03j：维护操作覆盖所有路由，信任按目标操作（P1-00 §10 Q49）**，并把结果接回 5c-2 的 App 侧。

**执行方说明**：本步获准修改 `mesh/**`、`Packages/SSHMonKit/**`、`App/macOS/**`、`App/Tests/**`。不得修改 `App/iOS/**`（5d）、`Packages/SwiftTerm/**` 和 P1-00。
工作区里有 **5c-2 未提交的改动**（已经审查，App 侧迁移通过），在它的基础上修改，不要回退。不要 commit。
产品尚无正式用户：不兼容旧版本，旧写法直接删除。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 **Q49**（本卡依据），以及 Q35、Q47、Q48
3. `docs/refactor/cards/P1-05.progress.md` 的「5c-2（Codex）」质询，以及「5c-2 审查（Claude）」
4. `mesh/connsvc/maintenance.go`（`sshMaintenanceRequest`、`syncForwards`）、`mesh/connsvc/openssh/`（`MasterManager`）、`mesh/netd/local_forwards.go`（原生 Mesh 转发）、`mesh/connsvc/http_trust_prompts.go`

## 范围

### 1. 维护操作按路由分派（Go）
- 删除 `sshMaintenanceRequest` 中「OpenSSH 不支持」「需要 SSH 服务器」两个分支。`test`、`deploy-key`、`forwards/sync`、`forwards` 统一先经 planner 得到路由，再按引擎交给对应的实现。三种实现放在同一个分派点，不得在多处重复 `switch`。
- **OpenSSH**：复用 Q47 的 ControlMaster，与终端、SFTP 共用同一个 master，同一身份只认证一次。
  - `test`：建立或复用 master，执行一次无副作用的命令；报告各阶段、`engine = openssh` 和 `engineReasons`。
  - `deploy-key`：通过 master 执行与 sshcore **同一份**追加脚本；把这份脚本提取成两种引擎共用的常量或函数。
  - 端口转发：用 `ssh -O forward -L …` 和 `-O cancel` 在 master 上增删转发。状态以实际监听为准；master 退出时，状态随之变为已断开。
- **Mesh 原生对端**：端口转发接入 netd 现有的 `StartLocalForward`、`StopLocalForward`、`ListLocalForwards`，由 `connsvc` 统一管理规则（与 sshcore 的 `syncForwards` 语义相同：按规则全量同步），返回同一个状态类型。`test` 报告对端可达性和路由。`deploy-key` 返回 `invalidRequest`，原因码为 `meshPeer`。
- 两种新路径都要有单元测试和契约 golden。转发规则的增删要覆盖「同步为空即全部撤销」。

### 2. 信任按目标操作
- `DELETE /v1/conn/trust` 改为请求体 `{target}`，由 Go 用 `conn.TrustName` 计算规范名后重置。删除按 host/port 重置的形式。
- Swift：`TrustService.reset(host:port:)` 改为 `reset(target:)`，`ConnectionClient` 和 `FakeConnectionService` 同步修改。
- App：删除 `App/macOS/App/AirTTYTrustReset.swift`，以及其中对 HOST_SSH 别名和私有地址的判断。调用方直接用服务器配置生成的 `AirTTYTarget` 调用 `trust.reset(target:)`。

### 3. App 侧接回
- 5c-2 中为这两个缺口显示的「暂不支持」错误全部删除，改为正常的功能路径。
- 检查器的端口转发区、测试连接、部署公钥，对 OpenSSH 主机和 Mesh 原生对端都可以使用。Mesh 对端的「部署公钥」按 Q48 和 Q49 置灰，并在 footnote 中说明原因（`meshPeer`）。

## 硬性要求
- Go 文件行数门禁、Swift 文件 500 行上限都要通过；Swift 6 严格并发；不新增依赖；不修改系统网络配置；不 commit；不修改 P1-00。
- 维护操作不得另建连接（Q47）：用测试证明对 OpenSSH 主机先开终端、再测试连接、再加转发，`ssh` 的认证只发生一次（数 master 的建立次数或提示次数）。
- 不得有 `Task.sleep` 或 `time.Sleep`、轮询、固定超时、一次性标志、吞错，也不得因为「某种路由不支持」而改用另一条路由的兜底。
- 以下扫描零命中：
  ```sh
  git grep -n "unavailable with OpenSSH\|operation requires an SSH server\|AirTTYTrustReset\|reset(host:" -- mesh App/macOS Packages/SSHMonKit/Sources
  ```

## 自查（写进结果）
1. 「操作 × 路由」的结果表：四种操作，分别对 sshcore、OpenSSH、Mesh 原生对端。
2. OpenSSH 转发的状态来源，以及 master 退出时的行为。
3. 还有没有补丁写法？有没有更好的设计？

## 验收
```sh
cd mesh && go vet ./... && go test ./... && cd ..
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
./scripts/test-all.sh
```
- 已知可以不修：iOS 构建在 5d 之前失败；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`。macOS App 测试必须全部通过。
- 端到端（真实 netd 和本机 SSH 夹具）：
  - 对强制 `openssh` 的目标：测试连接、部署公钥并用新密钥登录、建立转发并通过它传输数据，全程只认证一次。
  - 对子网私有地址目标：调用 `trust.reset(target:)` 后，再次连接会重新出现指纹确认。
  - 原生 Mesh 对端的转发：如果环境中没有可用对端，用 netd 的测试夹具覆盖，并在结果中写明。
  - 日志写到 `docs/refactor/phase-1-evidence/p1-03j-e2e.log`。

## 交付
- 在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3j（Codex）」一节；不要写单独的 result 文件。
- 日志写到 `docs/refactor/phase-1-evidence/p1-03j-test.log`。
