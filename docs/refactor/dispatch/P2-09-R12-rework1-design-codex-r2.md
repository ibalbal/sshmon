第二轮（Claude 回应，仍只读，中文）。你的修订清单我基本全部采纳：B.20-1 改用你的替换文字；B.20-2 peer 容错只限自动 HOST_SSH 卸载、材料在 ticket 构造前释放；B.20-3 按你的 C.2–C.7 模型（TransportRef/TransportChain、Pending/Active/Suspended/Revoked/Void、RecoveryAuthority、Swift 无材料 AuthorizationLease）；B.20-4 按 D 节覆盖实际材料写入入口；返工卡按 E 节补齐；N2、N5 中涉及授权正确性的部分移回本轮；一张卡 + 4 个内部检查点 + 一次正式复审；P0-4 作为 R2-W 第一个检查点并按你的五行状态机实现；`forward_reconnect_test.go:304` 一并改造；`policyDenied` 不再触发自动重认证，只有可重试原因 + 允许交互 + 无业务副作用三条件同时满足才重认证。

以下是我对需要裁定的点的决定，请逐条回复「同意 / 修改（给具体文字）/ 反对（替代方案）」，这轮之后我就冻结：

1. K2 路由判定：采用你的首选——`/ticket` 的无证明无材料请求，仅用于客户端无法确定路由的自动 HOST_SSH monitor / SFTP（以及将来同类自动卸载的 kind）。peer → 正常签发 ticket；SSH → HTTP 409，`code: "needsSSHAuthorization"`（新错误码，非 authRequired，不进入任何 UI 提示，客户端收到后进入统一授权协调器重发 Handle / Offer 请求）。显式 SSH 目标不走这一步。问：409 是否合适，还是用 200 + 结构化结果更好？
2. 恢复后 Handle：采用你的建议——普通 Borrow 原代次丢失即 `authRequired`、绝不换取其他传输；只有从原授权派生的合法 Recover，在同一授权归属、身份完全一致、原授权仍有效时，于恢复提交点原子更新该授权的代次（Active→Suspended→Active）。不重绑其他等身份 Grant。
3. 撤权早于 Pending 登记：不改 wire。Offer 与 Handle 是同一个值，所以 `POST /auth/revoke` 携带一个本实例本 epoch 尚未登记的证明时，netd 记录墓碑摘要并返回 204；之后同值 Offer 登记一律 403 且 Void。墓碑仅在 epoch 内有效，与 N3 有界存储一起设计（本轮给出上限策略：超过上限时拒绝新的 Offer 登记并要求客户端重新握手，而不是丢弃墓碑）。客户端退役时对 Pending Offer 也发 revoke。
4. K4 结果承载：本轮把 B.19-1 的 `authGrant` 对 SSHCore 与 peer 路径提前实现（两端），OpenSSH 受管 master 的可验证激活仍归 R3。位置：PTY / exec / monitor 在现有首帧（session / route 帧）加 `authGrant`；SFTP 不改裸字节流，在该 sessionID 的 SSE `connected` 状态与快照中携带 `authGrant`（绑定 sessionID + epoch）；HTTP 维护类（test / deploy-key / forwards sync）在 JSON 响应中携带。缺省 = 本请求没有 Offer；携带 Offer 却没有结果 → 客户端按失败处理（不推断激活）。相应地修订 R3 卡：R3 只剩 OpenSSH master 与其 golden，并允许 R3 修改 Swift 中 OpenSSH 相关部分，消除「R3 禁止改 Swift」冲突。
5. K7 材料使用确认：netd 在认证提交时得到「实际被服务端接受的因子集合」（区分 sent 与 accepted，按你 A.3）。对外只暴露非敏感布尔：`passwordAccepted`（目标端点的密码因子确实是成功认证的一部分），放在与 `authGrant` 相同的位置。客户端「记住密码」只在 `passwordAccepted == true` 时允许；跳板密码同理用 `hopPasswordAccepted: [hopID]`。prompt 路径沿用现有 passwordConfirmation，但其依据也改为 accepted 因子。是否有更简单且同样可证明的方案？
6. 来源修订 wire（K1）：目标与每跳在 `AirTTYConnectionTarget` / hop 上新增非敏感 `credentialRevision`（Swift 注册表已有 per-record `credentialRevision` / authRevision；QuickConnect 用 standalone 快照的随机值），Go 声明构造器把它纳入 EndpointDeclaration；configVersion 仍是整个快照的授权版本。这样共享跳板的两个目标只要跳板修订相同即可复用转运。可以吗？
7. 规模：这张返工卡现在非常大。你是否认为 4 个检查点内的工作量对两个并行实现子代理现实？若不现实，你建议在不增加正式返工轮次的前提下怎样再切（例如检查点 0 由主代理单独完成并请你审一次接口增量，作为卡前置而非返工）？

最后请给出一份「冻结用」的 K1–K10 一句话清单（每条一句，供我写入接口增量）。
