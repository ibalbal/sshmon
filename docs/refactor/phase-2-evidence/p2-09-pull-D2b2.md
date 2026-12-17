# P2-09 pull · D2b-2（2026-12-17）

**部分完成，未通过全量验收。** 仅 D2 第 3 项，未运行 git，未改 D2b-1 业务逻辑或 D3 转发、OpenSSH 文件。

## 迁移与删除（相对 mesh）

- 主代理复核上段已删除的 AuthGrant 注册表、预撤销、授权头、容量 503、409 needsSSHAuthorization、authOutcome 承载位、恢复权分组和旧能力。核对 wire、lifecycle、planner、FIDO2、HTTP 路由、peer 与 proto。本机版本及最低版本 2.0，强制 conn.credentialProvider 和 conn.credentialSplit，peer 维持 1.0。清理 conn/{credentials,errors}.go 中未用的 HasTargetPassword、ErrInvalidCredentials 及 connsvc/contract_maintenance_test.go 残留注释。为跑通脚本协议夹具，同步 ../scripts/e2e/lib/{conn.sh,conn_auth.py}，删除授权证明、撤销、请求材料和认证帧，按请求、端点和修订定向供密，exec 首帧为 RouteInfo。
- wire 子任务更新 conn/{WIRE.md,credential_structure_test.go,pty_contract_test.go}、conn/testdata/contract 下 p2-11/compat-matrix.json 和 p2-09/prompts.credential.available.{privateKey,passphrase,certificatePEM,externalKeyCertificates}.request.json。mobile 子任务迁移 mobile/runtime_{http,lifecycle}_test.go。e2e 子任务迁移 internal/testkit/e2e/conn_{control,maintenance,script_wire,scoped_trust,shared_transport,selftest}_test.go。

## 验证

Go 1.25.14，bash 加载 scripts/lib/go-toolchain.sh 后执行 sshmon_use_go_toolchain "$PWD"，复用 .build 缓存，GOFLAGS=-buildvcs=false。以下日志均在工作区 .build/d2b2/，全量各执行一次。

- RED → GREEN：脚本读 2.0 hello 原报缺能力，现通过。旧矩阵与缺失样例修正后 golden 通过。mobile 两例通过。go test ./conn ./connsvc ./sshcore -count=1 -run 精确选择 12 例全过（gates.log），含旧端拦截、ticket 失效、channel、恢复提交、双 provider、peer 零取材。
- mesh 下 go vet ./... 退出 1（vet.log）。D3 connsvc/openssh/control_test.go:76 仍按旧签名调用 BuildConnectionRequest。
- mesh 下 go test -race ./... 退出 1（race.log），29 包通过，无 DATA RACE 报告。除上述编译错误，connsvc 六例失败（52–68 行），涉及 helper 撤销、askpass 错误分类、**托管 PTY 延迟 stderr 泄露测试金丝雀**、Master 生命周期与重附着、缺钥转发未锁定。另有越界 cmd/airtty/control_test.go:55 固定断言 1.0，实际 2.0，未改。
- 根目录 scripts/e2e/selftest.sh 退出 1（selftest.log）。仅 D3 openssh-maintenance 失败，零提示后 credentialsRequired。direct、openssh、script-wire、共享密码连接、信任重置通过。共享场景一次 TCP、一次密码回调、一次提示。

## 删除边界与留项

在 mesh 执行 `rg -g '*.go' -g '!*_test.go' -c 'AuthGrant|authOutcome|\b(Offer|Handle)\b|needsSSHAuthorization|DialCredentials|conn\.authGrant|conn\.authOutcome' .` 分项结果见 rg.log。wire、控制协议、WIRE 和 golden 全部零命中。生产 Go 中授权 Offer/Handle 与其余旧协议符号为零，普通 Handle 仍用于 PTY、Windows、HTTP 等。**DialCredentials 非零**，七个文件见 rg.log，包括 conn/credentials.go 定义与 OpenSSH helper、转发依赖。删除会破坏禁止修改的 D3 调用方，留 D3 同步删除。无新增契约疑问。
