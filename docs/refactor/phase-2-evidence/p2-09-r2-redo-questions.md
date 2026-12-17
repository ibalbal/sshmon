# P2-09-R2 质询（Swift 子代理，2026-12-15）

以下各项契约/卡片未给出唯一解释，本轮按「最保守、不扩大授权」实现，请 Claude 裁定。

## Q1 HOST_SSH / OpenSSH 引擎下的「激活」边界
OpenSSH 引擎下认证由系统 ssh 进行，netd 回传的首帧（session/route）无法区分「本次 Offer 已登记授权」与「OpenSSH 独立认证成功」。现实现：非 netd 引擎的首帧一律 `activation.succeed()`。若 netd 对 OpenSSH 引擎不登记 grant，下一次 borrow 会得到 403/400 → 客户端显式 revoke + 重新认证一次（`testR2RejectedBorrowRevokesHandleAndReauthenticatesOnce` 覆盖）。是否需要 Go 在首帧携带显式 `grantActivated` 字段？（契约变更，需接口卡）

## Q2 变更 2 ① 的客户端识别方式
B.18 ② 只规定 netd 作废 peer 路由上的 Offer，未规定客户端如何知道。现实现：以首帧 route 的 `engine == netd` 判定为 peer 规划，作废本地 pending Offer（不产生 Handle）。若 Go 侧 peer 规划存在 `engine != netd` 的情形（例如 peer 主机自身 sshcore），客户端会误以为激活 → 下次 borrow 被拒后按 Q1 的回退路径恢复（多一次认证，不越权）。请确认判定依据，或在契约中加显式字段。

## Q3 macOS 钥匙串未做不可变修订
卡 R2 的不可变修订（pin R0 → add-only → CAS manifest）只在 iOS FleetCredentialVault 落地；macOS 仍是 CredentialsStore 固定账号 + `AirTTYCredentialBindingRegistry` 快照版本（身份/端点变化即撤销旧 source 与旧 Handle）。macOS 保存过程中崩溃不会跨端点发送（绑定校验在读取时），但不保证「R0 或 R1 完整」的字段级原子性。是否需要另开卡把 macOS 迁到同一修订存储？

## Q4 iOS `accountScope` 恒为 "local"
B.18 ③ 账号代次以 connsvc 观察到的 Caller.UserID + epoch 推进；iOS 修订账号 `rev/<scope>/...` 中 scope 目前恒为 `local`（无账号层）。账号层落地后需把 scope 接到真实账号 ID，否则切换账号时旧修订仍可被同一 vault 读到（目前只被 registry/epoch 失效保护）。已记入 pending。

## Q5 配置变化后 revoke 的时机
B.18 ④ 要求「配置快照变化后显式 revoke 旧 Handle」。现实现：`AirTTYCredentialBindingRegistry.syncSnapshot` 发现某目标快照版本推进 → 立即对该目标的已激活 Handle 发 `POST /v1/conn/auth/revoke`（异步，不等待），并使未完成 Offer 失效。若用户只改与认证无关的字段（例如显示名），快照版本不推进、不 revoke。请确认「与认证无关字段不触发 revoke」符合预期。

## Q6 卡片文件归属外的改动
为迁移全部调用方，修改了卡 R2 第 3 节未列出的文件：`App/macOS/Fleet/JumpChannelsView.swift`、NetdKill/Bench/Scenario 测试夹具、`App/Tests/SSHMonAppTests/P209Closure1AppTests.swift`（删除过时 Point3 测试）、`App/macOS/Fleet/ConnectionController.swift`（注入 `credentialStore` 以便测试替身，不碰真实钥匙串）。均为「迁移调用方」所必需，未扩大功能。请确认可接受。
