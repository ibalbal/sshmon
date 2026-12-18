# P2-09 pull · D2b-1（2026-12-17）

仅收尾 D2 第 2 项。保留拆分前已写入的第 3 项改动，未继续改协议版本或做删除审计。未运行 git。

## 已完成文件清单（相对 mesh，花括号表示同目录文件）

- 主代理 · `conn/prompt_events.go`、`connsvc/{business,service,http_plan_ticket,http_stream,http_sessions,tickets,sessions,stream_lifecycle}.go`。无材料入口，规划后只给本机 SSH 建业务所有者。区分 App 与 CLI 域，按 ConnKey 登记及退出参与者，接 CredentialSource、交互及信任回调。新认证以实际候选结果调用 Authenticated，复用和恢复不确认。消费前观察账号变化，在池锁内登记 ticket 取消器，失效拒绝消费。恢复保留原身份，拒密转 authRequired(credentialsRequired)。
- 流与 netd 子任务 · `connsvc/stream_{exec,monitor,monitor_lines,monitor_peer,sftp,pty,pty_hosted,pty_peer,pty_reconnect,pty_ssh_open}.go`、`netd/{inbound_streams,pty_inbound}.go`。托管 PTY 转移所有权，恢复只接受当前所有者参与，guest、peer 和卸载不向本机取材。
- 维护子任务及主代理 · `connsvc/{http_maint,maintenance,maintenance_forwards,remote_process,remote_process_maintenance,remote_process_ssh}.go`。test、deploy-key、forwards.sync 使用业务上下文，认证、信任、取消、策略错误返回结构化非 2xx，SFTP 迟到提交失败即关闭。转发只适配调用边界。
- 定向测试与夹具 · `connsvc/{pull_business,pull_harness,contract,contract_maintenance,http_stream,maintenance_authentication,maintenance_errors,remote_process_ssh,stream_pty_restore,stream_pty_ssh,p2_09_{c1_adopt,identity,r1_regression,reconnect,release,rw1_cp2,rw1_cp3_route,rw1_cp3_route_guard,rw1_cp3_sequence}}_test.go`、`netd/{conn_provider,host_ssh,pty_inbound,pty_sessions}_test.go`。另保留拆分前其他 stream 与扫描夹具的迁移。

## 验证

RED 复现账号切换后旧 ticket 仍能消费、恢复拒密错误分类、生命周期用例依赖旧 golden、FIDO2 用例依赖预读私钥。GREEN 改为业务所有者登记、恢复专用错误映射、生命周期独立断言和公开伴随密钥判定。双实例交接用首参与者登记作屏障，第二实例真实拨号，核对换提示 ID、定向确认、复用零重拨。未声称已覆盖两路真实并发拨号的全部交错。

Go 1.25.14，在 mesh 设置 GOFLAGS=-buildvcs=false，复用 .build 缓存。下列两次定向检查均 PASS，无全包门禁。日志为 `.build/d2b1-focus.log`（connsvc 10.859 s）、`.build/d2b1-race.log`（connsvc 9.658 s、netd 4.531 s）。

<details><summary>精确命令</summary>

```sh
cases='PullTicketInvalidation|PullPeerZeroMaterial|HTTPTicketLifecycle|P209RW1CP3FIDO2OnOpenSSHPlatform|SSHPTYReconnectStopsOnAuthAndHostIdentityErrors|HostedPTYGuestCannotOwnRecoveryPrompt|LateSFTPSubsystemCommit|SSHCoreMaintenanceAuthentication|HTTPNonInteractiveSSH|HTTPStreamTicketsShareSSHConnection|PullTicketAccountSwitch|PullParticipants|P209PullTicketOwnership|P209PasswordAReconnectScenario|SSHCoreHostKeyPromptMovesToNextAttachment|HTTPMaintenanceRejectsInlineMaterials|HTTPMaintenanceGoldens|HTTPEvictInvalidatesEveryRevision|SSHCoreMaintenanceAuthenticationSurvivesProbeFailure|P209C1Point3SingleAuthPerHost|P209C1R1PasswordCancelZeroShellOnZeroQuestionKbdIntPTY|P209IdentityReuseMultiHopAndExternalKeys|P209R1ExternalSignSSEImmutableAndZeroCertBytes|P209R1S7TicketResponseWriteFailureRevokesTicket|P209R1S7DeployKeyClearsSecretsAtAuthBoundary|P209R1B2ExternalKeyCertNeverDowngradesToBareKeyOnReconnect|P209R1B2InlinePrivateKeyReconnectClassifiesAuthRequired|SSHCoreReconnectWhileDetached|HTTPPlanAndTicketGoldens|SSHPTYInitialAuthFailureOnStream|SSHPTYReconnectAndAdminClose'
go test ./connsvc -run "^Test($cases)$" -count=1 -timeout=70s
go test -race ./connsvc ./netd -count=1 -timeout=100s -run "^Test($cases|PeerPTYExistingAttachmentDoesNotCreateProcess|HostSSHEndToEndTunnelDualACLNonSSHBlockAndLiveRevocation|ConnPeerPTYRecoversFromQUICDrop)$"
```
</details>

## 未完成文件清单与交界

- D2b-2 待核验 · `conn/{wire*,credentials,errors,lifecycle*,planner,sshconfig_fido2}.go`、`conn/WIRE.md`、`conn/testdata/contract/**`、`connsvc/{credentials,http_routes,http_util,control_protocol,peer_control}.go`、`proto/control_protocol.go` 及相关测试。拆分前已移除 conn 的 auth_grant_wire、auth_outcome_wire 和 connsvc 的 auth_{grant,borrow,control,publication,recovery}、旧授权测试及 oneTimeCredentials 等，已改本机版本和能力，尚未完成第 3 项验收。越界调用方 `mobile/runtime_{http,lifecycle}_test.go`、`internal/testkit/e2e/conn_{control,maintenance,script_wire,scoped_trust,shared_transport}_test.go` 仍引用旧协议，后续需明确迁移归属。
- D3 · `connsvc/{maintenance*forward*,openssh/**,openssh_runtime,helper_grant,http_internal,stream_pty_openssh}`、`sshcore/portforward*`。保留先前必要签名适配，OpenSSH 供材、转发恢复行为未验收。此前 TestP209ForwardMissingKeyLock 观察到 reconnecting，预期 authRequired。未跑全量 vet、race 或 selftest。无新增契约疑问。
