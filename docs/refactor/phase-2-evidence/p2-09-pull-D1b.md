# P2-09 pull · D1b（仅第 3、4 项）

仅修改 mesh/sshcore、指定的 mesh/conn 构造与规划路径及对应测试、本文。未运行 Git 命令。

## 实现与删除

- sshcore 新增 DialOptions.CredentialSource。按外到内的端点索引、角色、记录、地址、修订和单项 need 请求，区分 available、missing、stale、cancelled、unavailable。每次静默取材最多 5 秒且受本轮期限约束。同一端点同一因子只拉取一次，复用不拉取，私钥确认加密后才取口令。结果禁止 JSON 导出，握手结束清除缓存、来源与回调。
- ConnectionRequest、JumpConfig 删除 Password、PrivateKeyPEM、Passphrase、CertificatePEM，ExternalKeySpec 删除 Certificate。删除 clearConnectionRequestSecrets、原始材料参与的 MasterKey 摘要、transitMaterialAgrees、inlineKeyFingerprint。显式证书与伴生证书的实际指纹进入声明，转运校验实际接受的证书。
- 调度器清空已发送、已拒绝、已接受和待选候选，撤销签名及迟到应答。password 策略要求服务器接受密码因子，未知单问题按不可证明挑战处理。删除 submittedPasswords、staticPasswordTag、sshcore.AuthOutcome，改用 AuthenticationResults 按端点及 PromptID 表达候选归属。恢复和复用无确认。
- conn.BuildConnectionRequest(plan, step) 只构造声明。删除 DialCredentials.ValidateAgainst、validateEndpointCredentials、assembleConnectionRequest、certificateBlobFingerprint、EngineCheck.Resolve 及基于私密文件的预读。迁移构造、跳板、探测、认证与恢复测试夹具。

## 验证

仓库根目录执行 `source scripts/lib/go-toolchain.sh && sshmon_use_go_toolchain "$PWD"` 后进入 mesh，Go 1.25.14。

- RED · 旧请求保留 9 个材料字段，显式及伴生证书同路径替换均未改变声明。另复现无密码因子成功、历史候选残留、未知问题误判 OTP、迟到回答泄漏及缺材错误分类错误。
- GREEN · `go test ./sshcore -run '^TestPull(NoMaterialInRequest|CertificateReplacement|PerEndpoint|EncryptedKey|StatusAndRevocation|TransitCertificate)$' -count=1 -timeout=25s` 通过（0.967s）。auth_pull_test.go 六项、相关旧用例及 conn 构造器与 FIDO2 九项精确定向回归通过。证据见两个包内对应测试，含 credential_pull_test.go。
- `go vet ./sshcore/... ./conn/...` 通过。最后仅一次 `go test -race ./sshcore/... ./conn/...` 全通过，sshcore 14.438s、conn 3.700s、bypass 10.910s、sockopt 缓存命中。
- `go vet ./...` 未通过。connsvc/openssh/master_identity.go:39 仍传第三个参数并接收两个返回值，属派发单允许暂留的 connsvc 编译缺口。

## 留项与质询

D2/D3 仍需迁移 connsvc 旧调用、定向 provider 与 authResult 投递、删除 wire 层 DialCredentials 及授权协议。D1b 未改这些范围，未执行后续段。无新增契约疑问。
