# P2-09 pull · D2a（2026-12-16）

仅前置项和第 1 项。sshcore、conn 通过，connsvc 编译受阻，未完成端到端验收。

## 实现与删除

- 并行前置项（mesh/sshcore/{pool_handshake.go,auth_pull_gc_test.go}）。抽出 handshakeSSHWithConfig 保活实际配置。密码与来源共用专用对象，真实进程内 SSH 成功、拒密、服务器收密后屏障取消三路，保活 client（成功时）、配置、调度器与 pull，GC 后 weak.Pointer 均为空。临时跳过 pull.clear() 三路均 RED，恢复后 GREEN。
- mesh/conn/{prompts.go,prompt_events.go,wire_prompt.go,wire_events.go,prompts_test.go,prompts_provider_test.go}。按 epoch、账号及代次、实例登记。ProviderFlight.Join 按参与顺序选源，退出或断流有候选时重选并换提示 ID，供材后锁源，取消终止本轮。定向交互、credential（五种 need、五种结果、5 s 上限）、promptClosed、authResult。真实 SSH 验证密码候选归属。无 provider 旧实现超时、断流未重选均先 RED 后 GREEN。并行子任务迁移 prompts_test.go。
- mesh/connsvc/{events.go,http_events.go,http_trust_prompts.go,service.go,events_test.go,contract_test.go,maintenance_errors_test.go,contract_maintenance_test.go,p2_09_rw1_cp3_route_guard_test.go}。provider=1 注册并随流注销，错实例 403，私有事件不写公共游标、历史或快照。删除 publishPrompt、publishPromptClosed、eventHub.prompts、stopPrompt、ObservePromptEvents、promptEventObserver、broadcastPromptLocked、broadcastClosedLocked、expirePending、unwrapPromptReply、clonePromptAnswer 和广播测试。无身份 Respond 不再能应答。

## 测试（mesh，Go 1.25.14，GOFLAGS=-buildvcs=false，复用 .build 缓存）

- `go test ./sshcore -run '^TestPullHandshakeMaterialUnreachable$' -count=1` 通过，定向 `-race -count=10` 通过。
- `go test ./conn -run '^Test(ProviderAbsent|ProviderHandshake|ProviderSelection|ProviderStatuses|ProviderDisconnect|ProviderMaterialFields|PromptBrokerAskRespondKindsAndIsolation|PromptBrokerRespondValidationAndClosedHistory|PromptBrokerDirectedReplay|PromptBrokerTimeoutCancelSessionContextAndClose|PromptBrokerHighConcurrencyStress|PromptRespondRequestToPromptAnswer)$' -count=1` 通过。回环监听在沙箱内被拒，获准在沙箱外复测。
- `go test ./connsvc -run '^Test(SSEProviderIsolation|HTTPPromptGoldens|SSEExpiredLastEventIDReplaysSnapshot)$'` 编译失败。唯一一次整包 `go test -race ./sshcore ./conn ./connsvc` 总体 FAIL，sshcore 13.874 s、conn 3.441 s 通过。两次均卡在 D3 的 openssh/master_identity.go:39，旧 BuildConnectionRequest 仍传第三参并取两个返回值。

## 留项与契约疑问

D2b 需从真实业务入口绑定 flight 参与者、CredentialSource、交互与信任回调，并在新认证成功时调用 Authenticated(pc.AuthenticationResults())。D3 迁移 askpass 及 http_internal_test.go 的旧观察器。HTTP/SSE 测试未执行，未跑后续段。§4 未明确断流与补发的交界，当前新提示无来源即失败，已投递且无替代者的提示仅允许原实例在原期限内重连补收。私钥应答字段按 need 拼为 privateKey，待跨端确认。
