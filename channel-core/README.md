# SSHMon 通道核心实验原型

**当前状态：暂停此 Go 实验路线。此目录不属于 Swift Package 或 Xcode 应用目标，也未接入 SSHMon。它仅保留协议候选的研究记录，不能作为已完成的 macOS 通道核心。产品实现回到 Swift 通道管理与原生 C 协议核心的路线；Pi 的真实互通尚未验证。**

本轮只验证 macOS「Cisco IPSec」对应的 IKEv1 Aggressive Mode + Group PSK + XAuth + Mode-Config + ESP/NAT-T。尚未接入应用、监控或交互终端。IKEv2、L2TP/IPsec、PPTP 的适配尚未实现。

这不是 strongSwan 生产后端：为先验证私有数据路径，实验使用固定版本的 veepin 协议模块。strongSwan 的私有网络后端仍需另行适配和评估，不能把本轮测试视为 strongSwan 已集成。

## 构建和自测

需要 Go 1.25 或更高版本，在项目根目录运行：

```sh
bash channel-core/scripts/build.sh
./build/sshmon-channel self-test
```

自测包含两个同内网地址的独立 IKEv1 握手、XAuth、地址分配、ESP 双向加解密、错误共享密钥和密码拒绝、串包拒绝、关闭隔离。传输为内存队列，两端是同一实现，不能证明真实 UDP 或跨产品互通。另有 ICMP、TCP 握手与分段 SSH identification 的加密内存测试。

## 使用本机 Pi 配置测试

双击 `scripts/test-mac-ipsec.command`，或在本机终端运行：

```sh
./build/sshmon-channel probe --mac-service Pi --timeout 45s
```

程序仅读取系统配置中的网关、组名、账号，不读取钥匙串、不启动或更改系统 VPN。按提示输入内网服务器 IPv4、组共享密钥和 XAuth 密码；缺少组名或账号时也会提示。密码隐藏输入，终端回显在正常退出或取消时恢复。凭据不放在命令参数、环境变量、输出、日志或文件中。程序内存中仍会存在认证数据，本原型不声称能彻底擦除 Go 字符串的所有副本。

测试结束后关闭本次独立连接。只修改自己的进程和 UDP 套接字，不创建 TUN、主机路由、系统 DNS、代理或系统 VPN 配置。外层连接仍受系统网络和其他 VPN 的强制策略影响。

可用参数：

```sh
# 仅验证 VPN 握手与 DPD，不代表内网数据已通
./build/sshmon-channel probe --mac-service Pi --handshake-only

# 测试内网 ICMP，不执行 SSH 登录
./build/sshmon-channel probe --mac-service Pi --target 10.0.0.10 --ping

# 测试 SSH 服务是否返回 identification，不验证账号或执行命令
./build/sshmon-channel probe --mac-service Pi --target 10.0.0.10 --port 22
```

支持 `--config PATH` 或 `--config -` 从私有 JSON 文件或 stdin 读取测试配置。文件必须当前用户拥有、普通文件、权限 600，拒绝软链接。字段为 gateway、group、username、group_psk、password，以及可选 ike_port、natt_port。不要将真实凭据放入仓库。

## 结果含义

- `self_test_passed`：同实现内存协议自测通过，UDP 和真实网关没有被验证。
- `vpn_ready`：真实网关的 VPN 握手与地址分配成功，内网数据还未验证。
- `vpn_control_verified`：DPD 控制报文有响应，仍不证明内网可达。
- `inner_icmp_verified`：加密通道内收到了目标的有效 ICMP 回应。
- `inner_ssh_identification_verified`：通道内 TCP 建连且收到 SSH identification；没有 SSH 登录，也不包含主机密钥验证。
- `inner_tcp_result`：可区分 TCP 已连通但没有收到 SSH identification 的情况。
- `failed`：失败后退出，不尝试系统直连、不自动反复认证。

运行环境若返回 `bind: operation not permitted`，表示未获得 UDP 权限，不能据此判定网关或密码错误。自动执行环境当前禁止 UDP 绑定；真实网关测试必须在允许网络访问的正常本机终端执行。

## 现阶段限制

- 只实现 Cisco IKEv1 共享密钥 + XAuth 密码；需要 NAT-T，IPv4 网关和目标，不提供原始 ESP 回退。
- 协议候选仅提出 AES-256 / MODP-2048 等现有协商组合，不能承诺兼容所有旧网关。
- 上游 Cisco 引擎没有 SA rekey；探针生命周期最多两分钟，不可直接用于长期监控。
- 私有 TCP/IP 栈尚未完成。TCPBanner 只是有 SYN 重试、校验和及有序分段读取的有限服务探针，不是可供终端使用的 TCP 栈；不提供 net.Conn、DNS、通用 TCP 重传或大流量能力。
- 未完成真实网关、系统 VPN/Shadowrocket 并行共存测试和独立安全审计，不用于生产发布。

## 来源与本地修改

协议模块来源：<https://github.com/xen0bit/veepin>，固定提交 `bcac1789f0a7eaa7687b2777d6d6765fb87158e0`，MIT，许可保留在 `third_party/veepin/LICENSE`。只引入 Cisco/IKEv1、ESP、密码学及必要数据平面模块，不引入上游创建系统 TUN、主机路由、DNS 或 killswitch 的实现。

`third_party/veepin/sshmonadapter` 为 SSHMon 本地代码。上游文件修改包括：增加 IKE Session.Close，并在 Cisco Client.Close 停止重传计时器。裁剪模块的 Go 版本调整为 1.25；x/crypto、x/sys 固定为可用的 0.55.0、0.47.0，go.sum 保存校验值。具体文件及上游 blob 标识见 UPSTREAM.json。

下一步：真实 Pi 网关互通 → 校验同时运行其他 VPN → 决定生产协议引擎与私有 TCP/IP 栈 → 接入两条独立 SSH 连接 → 再实现页面。
