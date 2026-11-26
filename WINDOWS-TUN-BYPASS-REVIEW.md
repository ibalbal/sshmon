# Windows 端 TUN 绕过实现审查（待修复问题清单）

> 基线提交：`b9ae44f`（main）。本文档只列问题与修复方向，**未改任何代码**。
> 执行者请先读完「设计约束」，所有修改不得违反。

---

## 0. 背景与设计约束（必须遵守）

功能：SSH Mon 自身的两类连接可以绕过本机的「代理型 TUN」（Clash / mihomo / sing-box / v2rayN 等）：

1. **软件 ↔ sshmon 服务器**：netd 的 HTTP / WS 信令 / WSS 中继 / UDP 中继 / STUN，以及 MagicSock 的 P2P UDP。开关：`NetPreferences.BypassTUN`。
2. **A SSH 到 B 的外层 TCP**：通过 `ProxyCommand = sshmon-netd direct-dial` 实现。开关：全局 + 每主机策略。

硬性约束：

- **只做 per-socket 绑定**（macOS `IP_BOUND_IF`，Windows `IP_UNICAST_IF` / `IPV6_UNICAST_IF`）。**绝不修改系统路由表、DNS 设置、防火墙、环境变量**。
- **只绕过代理型 TUN**：拥有默认路由或很宽的拆分路由（`0/0`、`0/1`、`128/1`、`1/8`、`2/7`…）的虚拟网卡。**真正的 VPN**（公司拆分隧道、Tailscale `100.64/10`、WireGuard 私网段）**不得被绕过**。
- 系统路由本来就走物理网卡的目标：不干预。
- 绑定拨号失败必须回落到普通系统路由（已实现，见 `dialContextBypassTUN` 的 `triedPinned`）。
- 被连接的 B 端终端网络环境完全不受影响。
- iOS 不启用（`tun_bypass_other.go`，构建标签 `(!darwin && !windows) || ios`）。

相关文件：

| 文件 | 作用 |
|---|---|
| `mesh/netd/tun_bypass.go` | 跨平台：路由快照缓存、`decideBypassForRoute`（L470）、`hasProxyTUN`（L510）、`meshUDPBindInterface`（L522）、DNS 解析顺序、`dialContextBypassTUN`（L846） |
| `mesh/netd/tun_bypass_windows.go` | Windows：`GetIpForwardTable2` 读路由表（L135）、`IP_UNICAST_IF` 绑定、`GetAdaptersAddresses` 取 DNS（L227） |
| `mesh/netd/tun_bypass_darwin.go` | macOS：`netstat -rn` 解析、`IP_BOUND_IF` |
| `mesh/netd/magicsock.go` | `RefreshBypassTUNBinding`（L275）、`isVirtualInterfaceName`（L963）、`virtualIfSubstrings`（L931） |
| `mesh/netd/tun_bypass_test.go` / `tun_bypass_windows_test.go` | 测试 |

---

## 1. 【高】组播路由让普通虚拟网卡 / VPN 被误判为代理型 TUN

**位置**：`tun_bypass.go` `decideBypassForRoute` 中 `proxyLike` 判断（约 L479-485）与 `hasProxyTUN`（L510-517）。

**现状**：判定「代理型」的条件是该网卡上存在 `prefix.Bits() < 8` 的路由。

**问题**：Windows 路由表里几乎**每块网卡**都有 `224.0.0.0/4`（组播）路由，`/4 < 8` 命中。包括 Hyper-V / WSL 的 `vEthernet`、VMware、VirtualBox、公司 VPN 网卡。

**后果**：
- 装了 WSL / Hyper-V、没开任何代理的 Windows 机器上，`hasProxyTUN` 返回 true，MagicSock 主 UDP 被绑到物理网卡。**违反「不干预」**，并可能让 WSL/Hyper-V 网段上的对端打不通。
- 公司 VPN 若路由了一段**公网**网段（如 `203.0.113.0/24` 走 VPN 网卡），该网卡因组播路由被认为是 proxyLike，目标公网 IP 被强制绕过 VPN。连接会失败，再经回落成功，但白白多等最多 6 秒。

**修复方向**：两处判断都忽略组播前缀（`e.prefix.Addr().IsMulticast()`，IPv4 `224.0.0.0/4`、IPv6 `ff00::/8`），必要时也忽略 `255.255.255.255/32` 等广播。改在共享代码里，macOS 一并受益。

**测试**：在 `tun_bypass_test.go` 增加用例。
- 只有 `224.0.0.0/4` + 私网段的虚拟网卡：`hasProxyTUN == false`。
- 公司 VPN 网卡（`224.0.0.0/4` + `203.0.113.0/24`）上的目标：`decideBypassForRoute == false`。

---

## 2. 【中】路由选择只按路由 metric 排序，忽略网卡 metric

**位置**：`tun_bypass_windows.go` L199-200（`sort.SliceStable(... metric ...)`），配合 `lookupRoute`（`tun_bypass.go` L450）。前缀等长时取第一条。

**问题**：Windows 实际选路规则是：先最长前缀，再按 **路由 metric + 网卡 metric（`MIB_IPINTERFACE_ROW.Metric`）** 取最小。TUN 与物理网卡同时有 `0.0.0.0/0` 时，两者路由 metric 常常都是 0，结果取决于表顺序，可能选错。

**后果**：误判为「不经过 TUN」，于是不绕过，功能静默失效（不会断连）。`defV4` / `defV6`（主物理网卡排序，L209/L217）也可能选错。

**修复方向（二选一）**：
- a) 用 `GetIpInterfaceTable` 取每个网卡的 metric，按 `row.Metric + ifMetric` 排序。
- b) 对具体目标用 `GetBestRoute2` 询问系统实际会走哪条路由（等价 macOS `route get`），再用路由表判断该网卡是否 proxyLike。更权威，推荐。

**测试**：Windows 专属测试里构造/读取真实表，验证 TUN 网卡 metric 更低时判定为绕过。

---

## 3. 【中】仅靠网卡名（FriendlyName）识别虚拟网卡，会漏判

**位置**：`tun_bypass_windows.go` L143（`nameByIdx` 用 `net.Interface.Name`，即 FriendlyName）；`magicsock.go` `isVirtualInterfaceName` 子串表。

**问题**：FriendlyName 用户可改，很多常见名字匹配不到关键字：
- Clash Verge 旧版默认 `Meta`
- NekoRay `nekoray-tun`（子串表里是 `nekobox`，不匹配）
- OpenVPN TAP 显示为 `以太网 2` / `Ethernet 2`

**后果**：这些 TUN 被当作物理网卡，绕过静默失效（安全但没用），也可能参与「主物理网卡」排序。

**修复方向**：Windows 上改用 `GetAdaptersAddresses` 的 **IfType + Description** 判定，按 `IfIndex` 建立 `index → isVirtual` 映射，供 `readRoutingSnapshot` 和 `discoverPhysicalInterfaces` 使用。
- 物理网卡：IfType 为 `IF_TYPE_ETHERNET_CSMACD (6)` 或 `IF_TYPE_IEEE80211 (71)`，且 Description 不含 `Wintun` / `TAP-Windows` / `Hyper-V` / `VMware` / `VirtualBox` / `Virtual` 等。
- Wintun 的 Description 固定为 `Wintun Userspace Tunnel`，TAP 为 `TAP-Windows Adapter V9`。

注意：`routeEntry.iface` 目前是字符串名，`decideBypassForRoute` 用 `isVirtualInterfaceName(r.iface)` 判断。可以考虑在 `routeEntry` 增加 `virtual bool` 字段，由各平台在构建快照时填好，共享逻辑优先用该字段（macOS 侧仍可用名字前缀填充）。

---

## 4. 【中高】strict route 模式下绑定后的 UDP 被防火墙拦截

**场景**：sing-box / v2rayN / Hiddify 在 Windows 上常开 `strict_route`，用 WFP 拦截不经 TUN 的流量。

**现状**：
- TCP：绑定拨号被拒时一般会立即失败，`dialContextBypassTUN` 回落系统路由，问题不大。
- **MagicSock 主 UDP**（`RefreshBypassTUNBinding`，`magicsock.go` L275）：检测到代理型 TUN 就绑定物理网卡，之后所有 `sendto` 被 WFP 丢弃或返回 `WSAEACCES`，导致 **P2P 打洞和 UDP 中继全部失效**，只剩 WSS 中继。

**修复方向**：
- 绑定状态下，若发送连续返回 `WSAEACCES` / `WSAENETUNREACH`，或绑定后一段时间内 STUN / UDP 中继 pong 都没有响应，就解除绑定（ifIdx=0）并在一段时间内（如 5 分钟或直到网络变化）不再绑定。
- 记录日志，便于诊断。
- macOS 上 Network Extension 的 `includeAllNetworks` 有类似效果，同样适用。

---

## 5. 【低】`discoverLocalNonFakeDNSServers` 缓冲区重试逻辑

**位置**：`tun_bypass_windows.go` L230-248。

**问题**：3 次尝试都返回 `ERROR_BUFFER_OVERFLOW` 时，循环结束后仍去解析一块未填充的 `buf`。当前靠 `OperStatus` 检查偶然不出事。

**修复**：用 `ok` 标志记录成功，失败时直接 `return nil`。

---

## 6. 【低】MagicSock 双栈回退 socket 上 IPv4 绑定无效

**位置**：`magicsock.go` L208，`net.ListenUDP("udp", ...)` 的回退分支。

**问题**：`udp4` 创建失败时回退为双栈 socket（AF_INET6）。此时对 `IPPROTO_IP` 设置 `IP_UNICAST_IF` / `IP_BOUND_IF` 会静默失败。路径罕见。

**修复**：回退分支下对 IPv4 目标改用 `IPV6_UNICAST_IF`，或干脆在该情况下跳过绑定并记日志。

---

## 已确认正确的部分（无需改动）

- `mibIPForwardRow2` 布局 104 字节，与 SDK 一致；`MIB_IPFORWARD_TABLE2` 表头 8 字节对齐正确；`SOCKADDR_INET` 解析偏移正确（v4 @4，v6 @8）。
- `IP_UNICAST_IF`(31) 用网络字节序、`IPV6_UNICAST_IF`(31) 用主机字节序，均正确。
- 绑定失败不硬失败；`GetIpForwardTable2` 进程内调用，无子进程，不依赖系统语言。
- DNS 发现过滤了 Fake-IP、回环、链路本地以及 `fec0:` 占位地址。
- 控制通道 token 仅在 Windows 启用，Unix / macOS 行为不变。

---

## 验收要求

1. `cd mesh && go test ./netd/ ./proto/ ./mobile/` 在 macOS 全部通过；`GOOS=windows go build ./netd/cmd/sshmon-netd` 通过；`GOOS=ios` 仍使用 `tun_bypass_other.go`。
2. 新增的共享逻辑测试（问题 1）在 macOS 上可跑。
3. Windows 实机验证三个场景：
   - Clash / mihomo TUN 模式：服务器连接、direct-dial、P2P 均走物理网卡。
   - sing-box `strict_route: true`：TCP 能连；UDP 绑定失败后能自动解除绑定，P2P 或 UDP 中继恢复。
   - 只装 WSL / Hyper-V、不开代理：`hasProxyTUN == false`，不绑定任何 socket。
4. 不得引入任何修改系统路由、DNS、防火墙的代码。
