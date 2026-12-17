# P2-09 pull D3a · 转发与 OpenSSH

用户列出的回归均已转绿。全量 race 首跑有一条额外旧断言失败，修订后定向通过。依派工限制未重跑全量，不能标为全量 PASS。

## 实现与删除

- 转发代理修改 mesh/sshcore/{portforward,portforward_listener,portforward_route_test}.go、mesh/connsvc/{maintenance_forwards,maintenance_managed_forwards,p2_09_reconnect_test}.go。替换拨号前停旧监听，已建立流排空。作用域作废后禁止重拨，缺失密钥锁定，恢复后显式同步可用。按 §7 将 TestForwardSyncReplacesRouteAndRetiresItsStreams 改为 AndDrainsItsStreams，验证旧流仍能 echo、新入站走新目标。
- master 代理修改 mesh/connsvc/openssh/{argv,argv_test,control,control_test,master,master_identity,process,result,result_test,stderr_stream,p2_09_c1_hardening_test,p2_09_r1_s4_s5_test}.go。MasterKey 使用公开声明和作用域代次，每次启动独立 socket，取消时拒绝迟到 ready，显式借用失败不重启认证。删除 Options.Credentials、旧 controlPath、Evict 和 ClassifyExit 秘密参数。认证 stderr 只输出脱敏标记，退出错误只公开分类，覆盖未经过 askpass 的金丝雀。
- 主代理接入外部作用域、票据、维护、进程和托管 PTY 生命周期。分离仅取消提示绑定，PTY 退出释放业务。askpass 用定向 ProviderFlight 按端点和因子取材，保留解密后身份核验。删除 conn.DialCredentials 及其方法、authMaterial.creds、newAuthMaterial、credentialValue 和调用链凭据参数。CLI 断言改用 proto.ControlProtocolVersion。按 §4 将旧公共通知预期改为仅重附着实例可见；按 §10 以修订区分 master。helper_test.go 原要求返回部分原始认证诊断，未知秘密无法靠替换保证安全，改验完整遮蔽、固定分类和进程回收。
- 测试代理修改 mesh/conn/credential_structure_test.go 和 mesh/connsvc/{pull_harness,http_internal,http_internal_darwin,http_stream,contract_maintenance,p2_09_askpass_scan,p2_09_canary,p2_09_identity,p2_09_release,p2_09_r1_regression,p2_09_c1_adopt,p2_09_c1_openssh_lifecycle,stream_pty_openssh}_test.go。材料夹具仅留在测试 provider。未改 D2 业务逻辑。

## 验证

Go 1.25，日志目录 .build/d3a/。Go 命令在 mesh 执行。

- 定向 go test -race 的六个指定用例全部 PASS（focus.log），另八项 OpenSSH 和金丝雀测试 PASS（more.log）。新增启动取消、替换代次、监听作废、旧流排空与休眠作用域退役测试通过。
- go vet ./... 退出 0（vet.log 无输出）。go test -race ./... 退出 1（race.log），31 包通过，4 包无测试，仅 connsvc/openssh 的 TestManagedProcessDrainsAndReaps 旧文案断言失败，无 DATA RACE。只改该测试后 go test -race -v ./connsvc/openssh -run '^TestManagedProcessDrainsAndReaps$' 通过（recheck.log）。
- 根目录 scripts/e2e/selftest.sh 退出 0（selftest.log）。openssh-maintenance 在一次 TCP 拨号、一次密码回调和一次定向提示内完成终端、探测、两次部署、转发、清空和退出，第二条连接仅用部署密钥成功。

无契约疑问。D3 第 3 项删除审计及强制真实 sshd 专项不在本段。未运行 git。
