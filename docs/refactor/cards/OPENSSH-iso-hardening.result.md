# OPENSSH-iso-hardening（`P0-2`）交付结果报告

- **任务卡**: `OPENSSH-iso-hardening`（`docs/refactor/design/isolation-privacy-audit-20261225.md` §3 缺口 4 & §5 `P0-2`：OpenSSH 回退隔离加固）
- **基线提交**: `c6db4e22`（`c6db4e22deb0ba92e93fcc60cdfb56aa78bd8ad3`）
- **工作分支**: `swarm-openssh-iso-codex-d1be0622`（独立 `share` worktree，未合并至主分支、未推送远端）
- **代码与测试提交**（基于 `c6db4e22`）:
  1. `63ea8664` — `feat(openssh): fail-close GSSAPI delegation and neutralize inherited SetEnv across all modes (P0-2)`
  2. `45331189` — `test(openssh): add real ssh -G and ControlMaster wire isolation suite for P0-2`
  3. （本结果报告与 Codex R1–R3 审查结论见随后的 `docs(refactor)` 提交）
- **Codex 只读对抗审查结论**（`gpt-6.3-astra`, `model_reasoning_effort=high`, 原封不动携带省额度要求）:
  - R1 (`docs/refactor/dispatch/OPENSSH-iso-hardening-review-codex.last.md`): `REQUEST_CHANGES (P0: 0 | P1: 1 | P2: 1)` — 识别出复用 `ControlMaster` 上主连接 `SetEnv` 与复用 `PTY` 的覆盖串用风险及无 GSSAPI Linux OpenSSH 探测问题。
  - R2 (`docs/refactor/dispatch/OPENSSH-iso-hardening-review2-codex.last.md`): `REQUEST_CHANGES (P0: 0 | P1: 0 | P2: 1)` — 确认 R1 P1 结构性关闭，指出 GSSAPI 探测存在用被测值做跳过前提的循环依赖。
  - R3 (`docs/refactor/dispatch/OPENSSH-iso-hardening-review3-codex.last.md`): **`APPROVE (P0: 0 | P1: 0 | P2: 0)`**。
- **受保护边界检查**:
  - `git diff c6db4e22..45331189 --stat -- App/ Packages/ docs/ scripts/` 返回空（0 修改）；`docs/refactor/BACKLOG.md` 未修改（待合入主分支时由统筹统一更新）；预存未跟踪 `.agents/skills/emil-*` 未触碰；零接触 `~/.ssh/*` 与 `~/Library/Application Support/AirTTY`。

---

## 1. 做了什么

### 1.1 OpenSSH 回退隔离实现（Commit `63ea8664`，单源归属 `mesh/connsvc/openssh/argv.go`，498/500 行）
- **Fail-closed 禁用 GSSAPI 凭据委派**：新增单源辅助函数 `isolatedArguments(config string) []string`（`mesh/connsvc/openssh/argv.go:284-286`），统一向 `endpointArguments`（覆盖 `PTY`/`Script`/`Command`/`SFTP`/`MasterOnly` 及全部 `jumpProxy` 跳板）与 `controlArguments`（覆盖复用 mux 客户端、控制退出与转发控制）注入 `-F <config> -o GSSAPIDelegateCredentials=no`。保留 `~/.ssh/config` 中的 `GSSAPIAuthentication yes`（与 `mesh/conn/engine.go:174-175` 回退触发语义一致），彻底阻断 A 侧 Kerberos TGT 被静默委派至 B 或跳板主机。
- **全模式中和继承的 `~/.ssh/config` 与 `/etc/ssh/ssh_config` `SetEnv`/`SendEnv` 泄露**：
  - 经本机真实 `OpenSSH_10.3p1` 实测确认：OpenSSH 拒绝 `-o SetEnv=none`（`Invalid SetEnv.`），`SetEnv` 采用 first-match-wins；且在 `ControlMaster` 复用下，OpenSSH `muxclient` 不通过 mux 协议发送 `-o SetEnv`，而是由主连接向每个复用会话发送**主连接自身**的 `SetEnv`，并按**主连接自身**的 `SendEnv` 白名单过滤复用客户端传来的 `SendEnv`。
  - 在 `prepareArguments` 生成的暂存配置（`mesh/connsvc/openssh/argv.go:203-207`）中写入：
    `SetEnv _=\nInclude ~/.ssh/config /etc/ssh/ssh_config\nHost *\n  SendEnv -*\n  SendEnv COLORTERM\n`
    - 顶层 `SetEnv _=`（POSIX 特殊参数 `_` 空值，不含任何 `AIRTTY` 产品指纹、不与 `COLORTERM` 冲突、被默认 `sshd_config` 拒绝、在 `AcceptEnv *` 宿主也会被 POSIX shell 执行立即覆盖）位于 `Include` 之前，先手抢占 `SetEnv`，彻底中和顶层、`Host`、`Match all`、`Match final all` 及嵌套 `Include` 内的全部继承 `SetEnv`。
    - 末尾 `Host *\n  SendEnv -*\n  SendEnv COLORTERM\n` 清除全部用户/系统 `SendEnv` 通配符与默认 `LANG LC_*`，仅为主连接保留 `COLORTERM` 通道白名单。
    - 无别名主连接（`opts.Target.SSHConfigAlias == "" && opts.Mode != PTY`，`mesh/connsvc/openssh/argv.go:237-239`）附加 `-o SendEnv=COLORTERM` 且不设任何 `SetEnv`，保证直连主连接同样允许后续复用 `PTY` 发送 `COLORTERM=truecolor` 且非 `PTY` 线缆零变量。
- **消除 `ControlMaster` 复用环境串用（不拆分单主连接复用，无双重 FIDO2/密码提示）**：
  - `commandArguments` 的 `PTY` 模式（`mesh/connsvc/openssh/argv.go:327`）由 `-o SetEnv=COLORTERM=truecolor` 改为 `-o SendEnv=COLORTERM`。
  - `HelperEnv.env(mode Mode)`（`mesh/connsvc/openssh/argv.go:244-257`）仅在 `mode == PTY` 时写入 `COLORTERM=truecolor`。
  - `Invocation.Environment(term string)`（`mesh/connsvc/openssh/argv.go:259-282`）无条件剥离宿主 `os.Environ()` 中的 `COLORTERM`（不再因 `term == ""` 透传本机 `COLORTERM`，也不再对非 `PTY` 盲注 `COLORTERM=truecolor`）。
  - 结果：无论 `MasterOnly → PTY`、`Script → PTY` 还是 `PTY → Script`（带别名或直连），所有 `PTY` 会话均可靠收到 `COLORTERM=truecolor`，所有非 `PTY` 会话均零 `COLORTERM` 泄露且零继承 `SetEnv`/`SendEnv` 泄露。

### 1.2 确定性实证测试套（Commit `45331189`）
- `mesh/connsvc/openssh/argv_test.go`（295 行）：扩展 `TestBuildArgumentsAndEnvironment`，覆盖全部 5 种模式（`Script`/`PTY`/`SFTP`/`Command`/`MasterOnly`）、`GSSAPIDelegateCredentials=no`、`-o SendEnv=COLORTERM` 及宿主 `COLORTERM=local-only` 剥离策略。
- `mesh/connsvc/openssh/isolation_test.go`（499 行，零 `time.Sleep`，零触碰真实 `~/.ssh/*`）：
  - `openSSHSupportsGSSAPI`：独立执行 `ssh -G -F /dev/null localhost` 探测两个 GSSAPI 键是否存在，异常退出直接 `t.Fatalf`（零吞错、无循环依赖）。
  - `TestAliasIsolation`：覆盖 5 种配置形态（`global`/`host`/`match`/`final`/`nested` 双层嵌套含系统配置槽）× 5 种模式 + 双跳板 `JumpAliases` + `mixed_jump_alias_only`；含非空洞正对照断言（未加固配置确实泄露 `gssapidelegatecredentials yes`、`setenv PRIVATE=<name>`、`sendenv *`）与加固后别名保留断言（`host`、`gssapiauthentication yes`、`serveraliveinterval 37`）。
  - `TestDirectIsolation`：验证无别名（`-F /dev/null`）全 5 种模式均零 `setenv` 且强制 `gssapidelegatecredentials no`。
  - `TestReusedIsolation`：验证已认证复用 `ControlMaster` 全 5 种模式使用 `-F /dev/null`、强制 `gssapidelegatecredentials no` 且仅 `PTY` 带 `sendenv COLORTERM`。
  - `TestMultiplexReuseWireIsolation`：搭建真实 `golang.org/x/crypto/ssh` `AcceptEnv *` 测试服务端与真实 `/usr/bin/ssh` `ControlMaster`，直接通过生产 `inv.Environment(term)`（注入宿主 `COLORTERM=local-only` 与 `PRIVATE=from-local-env`）实测 `alias=false` 与 `alias=true` × `MasterOnly_to_PTY`、`Script_to_PTY`、`PTY_to_Script` 全部 6 组真实线缆复用环境。

---

## 2. 删除与移除的旧实现 / 符号（0 命中证明）

- 移除 `commandArguments` `PTY` 分支中导致 `ControlMaster` 复用串用且在复用客户端失效的 `-o SetEnv=COLORTERM=truecolor`（替换为 `-o SendEnv=COLORTERM` + `HelperEnv.env(PTY)`）。
  - 验证：`git grep -n "SetEnv=COLORTERM" -- mesh/` → **0 命中**。
- 移除 `Invocation.Environment(term)` 中仅在 `term != ""` 时剥离 `COLORTERM` 并在非 `PTY` 场景向 `env` 追加 `COLORTERM=truecolor` 的旧逻辑。
- 移除无参数 `HelperEnv.env()` 签名（统一迁移至 `HelperEnv.env(mode Mode)`，全部 2 处调用点位于 `argv.go:118,180`）。

---

## 3. 测试命令与输出摘要

1. **Go 静态检查、文件行数与格式卫生**:
   - 命令：`bash scripts/check-go-file-size.sh && gofmt -l mesh/connsvc/openssh/ && git diff --check c6db4e22..45331189 && (cd mesh && go vet ./...)`
   - 结果：`PASS: Go file size limits (395 non-test files scanned, 69 legacy exceptions)`；`argv.go` = **498/500 行**；`gofmt -l` 0 输出；`git diff --check` 0 告警；`go vet ./...` 退出码 0。
2. **受影响包全量 `-race` 测试**:
   - 命令：`go test -C mesh -race -count=1 ./connsvc/... ./conn/...`
   - 结果：全部通过（`sshmon/mesh/connsvc` 44.0s、`sshmon/mesh/connsvc/openssh` 7.1s、`sshmon/mesh/conn` 5.1s、`sshmon/mesh/conn/bypass` 18.1s、`sshmon/mesh/conn/sockopt` 3.5s）。
3. **无头标准与 Go 全量门禁（无 GUI、无外部夹具、隔离数据目录）**:
   - 命令：`TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/airtty-openssh-iso-data ./scripts/test-all.sh --only standards,go`
   - 结论：**`PARTIAL`（退出码 `0`，源码一致性：`一致`，总耗时 `2m59s`）**
   - 摘要路径：`.build/test-all/20261226-171428-70053/summary.txt`
   - 步骤明细：
     - `apple-standards`: **PASS** (`0m07s`)
     - `data-isolation`: **PASS** (`0m02s`)
     - `unwired-hooks`: **PASS** (`0m00s`)
     - `go-file-size`: **PASS** (`0m00s`)
     - `go-vet`: **PASS** (`0m22s`)
     - `go-test`: **PASS** (`1m11s`，**2211 通过 / 0 失败 / 2 跳过 / 4 无测试包**)
     - `go-race`: **PASS** (`1m15s`，**1308 通过 / 0 失败 / 1 跳过**)
     - `required-tests`: **PASS** (`0m00s`，3/3 Go 必跑真实进程用例全部 PASS)

---

## 4. 证据路径

- Codex R1 审查结论：`docs/refactor/dispatch/OPENSSH-iso-hardening-review-codex.last.md`
- Codex R2 审查结论：`docs/refactor/dispatch/OPENSSH-iso-hardening-review2-codex.last.md`
- Codex R3 终审结论：`docs/refactor/dispatch/OPENSSH-iso-hardening-review3-codex.last.md`（`Verdict: APPROVE`, `P0: 0 | P1: 0 | P2: 0`）
- 无头门禁摘要：`.build/test-all/20261226-171428-70053/summary.txt`

---

## 5. 未完成项 / 待后续合入阶段执行

- 本次为 100% 无头 Go 加固卡（未修改任何 Swift/App/iOS 代码），按要求未执行会弹窗抢焦点的 macOS GUI `xcodebuild test` 与完整双轨（Direct + MAS）门禁；待用户结束真机实测并合入主分支时随阶段全量双轨门禁一并覆盖。
- `docs/refactor/BACKLOG.md` 与 `docs/refactor/design/isolation-privacy-audit-20261225.md` 的状态关闭由统筹在合入主分支时统一更新。
