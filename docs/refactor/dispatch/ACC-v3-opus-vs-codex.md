请少用点额度，输出、思考和质量不变。

你是只读对抗审查者。不要修改任何文件，不运行构建或测试。HEAD = c6db4e22。

背景：你上一轮对 ACC v3 的审查结论在 `docs/refactor/dispatch/ACC-v3-design-codex.last.md`（REVISE_BEFORE_SPLIT）。设计稿 `docs/refactor/design/mesh-membership.md`，纪律见 `AGENTS.md`「设计与审查纪律」#1–#8（单一所有者、结构化作废、只防真实信任边界、不过度设计）。Lead Architect（Opus）全盘采纳你的三条所有权结论和绝大多数 P0/P1，只对下列 10 点提出简化或反对。请逐条给出 AGREE / AGREE-WITH-CONDITION / DISAGREE，DISAGREE 必须给出具体反例与文件:行。只读必要文件，不要全仓扫描。每条不超过 6 行，最后给一行总体裁定（APPROVE_FOR_M0 / REVISE）。

PB-1（P0-04）删除节点自签策略，而不是给它加 policyRevision。
自己设备的能力三档是宿主本机偏好，唯一所有者是宿主 RemoteAccess；服务端只保存宿主发布的、无签名的只读展示投影；任何设备都不能经服务端修改宿主能力（远程紧急手段 = 断开访问 / 撤销共享 / 移除设备 / 在所有设备登出）。删除 `proto.SignNodeSelfPolicy/VerifyNodeSelfPolicy`（`mesh/proto/models.go:327-417`）、服务端提权拦截（`mesh/server/handlers_nodes.go:655-699`）、服务端→节点策略回推合并（`mesh/netd/daemon.go:3557-3611`）、`PolicySignature` 字段。共享 / Grant 仍以服务端为权威。理由：现状是同一份策略两个写入者（本机 + 服务端远程收紧），签名与时间窗正是为两写入者打的补丁；一方独占后「旧策略覆盖新策略」整类消失。

PB-2（P0-11）OnlineSession 只在内存，永不落盘。
落盘只有：身份库（DeviceIdentity: Provisioning → Registered → Removing → Removed）、凭据、`desiredOnline(principalRef)`、幂等待办（register / remove / revokeRefresh，带 operationID）。启动永远从 Offline 开始，若 desiredOnline 则全新 Connecting → 新 OnlineSessionID。不持久化 Connecting / GoingOffline。理由：LocalHost = netd 进程，崩溃时全部内存中的远端状态随进程消失，不存在可复活的旧根；你表中「换号中途」「启动不能从 Connecting 恢复」整类消失，只保留身份注册 / 移除 / refresh 轮换三行。iOS：Go MembershipSupervisor 独占，Swift Keychain 只作存储后端。

PB-3（P0-01 / P0-05 / P1-01）键按所有者，不复制所有者的属性。
AccessID 在且仅在一个 OnlineSession、一个已验证对端连接、一个授权来源下签发，并随其关闭。因此 BackendKey = AccessID + StreamKind + 规范化已验证目标 + BackendID；不在每个键里重复 OnlineSessionID / GrantID / 对端身份（两份状态）。ptyhost 的远端控制租约、关闭裁定、附着成为 AccessID 的子对象，访问关闭时丢弃而不是保留。OnlineSessionID 只出现在比 OnlineSession 对象活得更久的地方：服务端授权租约、审批投递（P3-04）、网络事件投影域。

PB-4（P0-08）冻结不变量 + 一个原语，而非五个动词。
`access.Run(ctx, fn)`：持在途计数进入闸门，闸门已关返回 accessRevoked；fn 内创建的资源登记到 access，Run 返回前完成登记。`access.Close()`：关闸 → 取消 ctx → 锁外关闭已登记资源 → 等待在途 Run 结束。不变量：Close 返回后该访问零新副作用；已提交到 OS/网络的不追回。

PB-5（P0-06 / P1-03）授权同步 = 整份快照替换 + 短授权租约，不做有序增量订阅。
宿主按 revision 原子替换整份授权快照；任何缺口、乱序、重连都重新拉整份。服务端在信令上续约宿主授权租约（建议 120 s）；撤销 = 服务端推送新快照并停止续约；宿主分区时最坏在租约到期内关闸。删除长期离线 GrantTicket 准入与撤销列表裁剪问题。Share.expiresAt 是产品期限，租约只管在线认证。

PB-6（P1-05 / §6.3C）无已发布版本（`docs/refactor/BACKLOG.md:87`「无已发布版本」）。
不做存量确定性 NodeID 迁移：旧身份在服务端一次性退役，用户重新登录得到随机身份并重新审批 / 重建共享。兼容矩阵收敛为单一协议主版本闸：任一方主版本不符 → 副作用前 upgradeRequired，不做按组合的降级逻辑。（需用户确认无外部存量用户。）

PB-7（隐私 P0-1）拆成 P0-1a 独立卡先行 + P0-1b 进 M2。
P0-1a：PortMapper 单一所有者、有限租约、删除永久 UPnP 回退（`mesh/netd/portmapper.go:634-648`）、Close 封闭迟到 storeMapping（`portmapper_status.go:65-82`）、Go+Swift 默认 EnablePortMap / PublicSTUN = false。这些是终态，M2 不重做；M2 只把构造移入 MeshRuntime（P0-1b：离线零 socket / LAN 信标 / STUN）。不在 M1 加「未登录则跳过」分支。

PB-8（隐私 P0-4 / 你的 P0-14 本机控制面一行）同 OS 用户不是信任边界（`docs/refactor/BACKLOG.md:106` 用户裁定）。
不给 `c.sock` 加令牌；在源头修：服务端按查看方投影，B 的 netd 在跨账号 / Relay-Only 下根本收不到 A 的候选地址与主机指纹。把主机登录进账号 = 信任它持有账号令牌，作为产品披露。

PB-9（P0-03）单会话共享的「当前画面」不另弹确认。
创建共享时界面明示「对方将看到当前屏幕，不含之前的历史」；visibleFromOffset = 共享开始；初始帧只含当前渲染屏幕，不含 scrollback。

PB-10（P0-02）不新增 SessionIncarnationID 类型。
远端可达会话一律使用宿主签发、永不复用的 ID（`mesh/ptyhost/host.go:136-140` 带宿主 epoch 前缀）+ shellGeneration；删除远端路径的调用方自带 SessionID。单会话授权绑定 LocalHostID + 宿主签发 SessionID + shellGeneration，会话结束即终态。
