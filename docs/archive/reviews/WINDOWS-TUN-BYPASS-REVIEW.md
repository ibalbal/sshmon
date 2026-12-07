# Windows 端 TUN 绕过实现审查（待修复问题清单）

> **状态：已解决（历史审查记录）** — R1（6 项，提交 `660df7a`）与 R2（PPPoE/WWAN、按族 UDP 熔断、路由签名重置，提交 `5373f7a`）修复均已合入 `main`。
> 本文档已归档至 `docs/archive/reviews/`，保留供设计约束与 Windows 实机三场景验收参考（权威规划见 [docs/AIRTTY-MASTER-PLAN.md](../../AIRTTY-MASTER-PLAN.md)）。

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

---
---

# 第二轮审查（基线 `660df7a`）

第一轮的 6 个问题已在 `660df7a` 中全部修复，审查通过，**不要回退这些修复**：
- `isBroadUnicastPrefix` 排除组播
- `GetBestRoute2` 选路，并按路由 metric + 网卡 metric 排序
- 按 IfType + TunnelType + Description 判定虚拟网卡
- `udpBypassGuard` 熔断
- DNS 缓冲区 `ok` 标志
- 双栈回退跳过绑定

本轮是新发现的问题。依然遵守第 0 节的全部设计约束。下文行号均基于 `660df7a`。

---

## R2-1.【高】PPPoE 拨号 / 蜂窝网卡被当成代理型 TUN

**位置**：
- `mesh/netd/tun_bypass_windows.go:193` `classifyWindowsAdapterVirtual`：IfType 不是 6 / 71 就判为虚拟。
- `tun_bypass_windows.go:56`：描述子串表里有 `"wan miniport"`。
- `mesh/netd/magicsock.go:988`：`virtualIfPrefixes` 含 `"ppp"`，macOS 同样受影响。
- `mesh/netd/tun_bypass.go` `selectPhysicalInterfaceFromList`：最后一级回退是「任何有地址的物理网卡」，即使它没有默认网关。

**现象**：
- Windows PPPoE：IfType=23（`IF_TYPE_PPP`），Description=`WAN Miniport (PPPOE)`。
- 蜂窝 WWAN：IfType=243 / 244。
- 这些网卡持有真正的上网默认路由，却被判为虚拟网卡。于是 `hasProxyTUN == true`，`decideBypass == true`，然后被绑到底层「以太网」上。而以太网只是 PPPoE 的承载口，没有网关，上不了网。

**后果**（没开任何代理也会发生，**直接违反「不干预」**）：
- 每个 TCP 连接先在绑定路径上等最多 6 秒，再回落。
- MagicSock 主 UDP 被绑后发不出去，熔断要 12 秒才触发；5 分钟后再次绑定，周期性断 P2P。

**修复方案（两层都要做）**：

### A. 正确分类（Windows）

在 `classifyWindowsAdapterVirtual` 里，**先于**通用规则加白名单，把下列网卡判为物理上行网卡：
- `IfType == 23 (IF_TYPE_PPP)` 且 Description（不区分大小写）含 `pppoe`。PPPoE 是物理上行；PPTP / L2TP / SSTP / IKEv2 的 Description 分别是 `WAN Miniport (PPTP)` / `(L2TP)` / `(SSTP)` / `(IKEv2)`，这些仍判为虚拟。
- `IfType == 243 (IF_TYPE_WWANPP)` 或 `IfType == 244 (IF_TYPE_WWANPP2)`：蜂窝网卡，判为物理。

同时把描述子串表里的 `"wan miniport"` 改为只匹配 VPN 型 miniport：`"wan miniport (pptp"`、`"wan miniport (l2tp"`、`"wan miniport (sstp"`、`"wan miniport (ikev2"`、`"wan miniport (ip"`、`"wan miniport (network monitor"`。或者保留子串匹配，但让上面的白名单优先返回。

常量建议：

```go
winIfTypePPP     = 23
winIfTypeWWANPP  = 243
winIfTypeWWANPP2 = 244
```

### B. 通用兜底（共享代码，macOS 一并受益）

无论分类对不对，都必须保证「绑过去的网卡确实能上网」：

1. **只有存在物理默认路由时才允许绕过**。在 `shouldBypassTUNFor` 和 `meshUDPBindInterface` 中，如果目标族的 `snap.defV4` / `snap.defV6` 为空，即没有任何非虚拟网卡持有默认路由，就直接返回「不绕过」（0 / false）。
   - 代理 TUN 场景下物理默认路由仍然存在：macOS 是 scoped default `UGScIg en0`，Windows 是物理网卡自己的 `0.0.0.0/0`（metric 更高）。所以正常场景不受影响。
   - PPPoE 场景下以太网没有默认路由，`defV4` 为空，于是不绕过。
2. **非局域网目标只能绑到持有默认路由的物理网卡**。修改 `selectPhysicalInterfaceFromList`：
   - 规则 1（回环 / Fake-IP 返回 0）不变。
   - 规则 2（直连子网最长前缀匹配）不变，局域网目标照常可以绑到所在网段的网卡。
   - 规则 3（默认路由物理网卡）不变。
   - **删除规则 4**：「第一个有地址的物理网卡」的兜底改为返回 `(0, "")`，即不绑定，走系统路由。
3. macOS 的 `"ppp"` 前缀保持不变。macOS 上 `ppp0` 既可能是 PPPoE，也可能是 L2TP VPN，靠第 1、2 条兜底即可：PPPoE 时 en0 没有默认路由，所以不会绕过。

**测试**（`tun_bypass_test.go`，macOS 可跑）：
- PPPoE 场景：`default → ppp0`，`192.168.1 → en0`（无 en0 默认路由），目标 `203.0.113.10` 时 `shouldBypass` 的纯函数版本为 false，`meshUDPBindInterface` 的纯函数版本为 0。可能需要把 `defV4` 判断抽成接收 `routingSnapshot` 的纯函数以便测试。
- `selectPhysicalInterfaceFromList`：没有默认路由的物理网卡 + 公网目标，返回 `(0, "")`；同网段目标仍返回该网卡。
- `tun_bypass_windows_test.go`：`classifyWindowsAdapterVirtual` 的用例：
  - `(23, 0, "宽带连接", "WAN Miniport (PPPOE)")` → false
  - `(23, 0, "VPN", "WAN Miniport (L2TP)")` → true
  - `(243, 0, "手机网络", "Generic Mobile Broadband Adapter")` → false
  - `(53, 0, "Meta", "Wintun Userspace Tunnel")` → true

---

## R2-2.【中】熔断计数过于敏感，无关错误会误关绕过

**位置**：
- `mesh/netd/tun_bypass.go:94` `udpBypassGuard.OnSendResult`
- `mesh/netd/magicsock.go:572-586` `writePrimaryUDPTracked`
- `isSocketBypassBlockedError`：`tun_bypass_windows.go:140`、`tun_bypass_darwin.go:115`、`tun_bypass_other.go:43`

**现象**：
- `isSocketBypassBlockedError` 把 `ENETUNREACH` / `EHOSTUNREACH`（Windows 为 `WSAENETUNREACH` / `WSAEHOSTUNREACH`）也当作「被拦截」。
- `OnSendResult` 对**所有**发送计数，不区分是哪个 socket、那个 socket 是否真的被绑定。
- 纯 IPv4 网络下，打洞向对端公布的 IPv6 候选发包，`udp6Conn` 本来就没绑定，自然返回「网络不可达」。连续 3 次就让 IPv4 绑定被熔断 5 分钟。

**修复方案**：
1. `isSocketBypassBlockedError` 只认「被拒绝」类错误：
   - Windows：`WSAEACCES`
   - macOS / 其他：`EACCES`、`EPERM`

   去掉 `*UNREACH`。
2. 区分 socket 是否被绑定。在 `writePrimaryUDPTracked` 里根据实际使用的 socket 判断：
   - 用 `udpConn` 时，看 `m.boundIfIdx4.Load() > 0`；
   - 用 `udp6Conn` 时，看 `m.boundIfIdx6.Load() > 0`。

   只有该 socket 当前被绑定，才调用 `bypassGuard.OnSendResult`，否则跳过。
3. （可选）guard 分为 v4 / v6 两个实例，各自熔断，避免一个族的问题连带另一个族。若实现成本高，至少做到第 1、2 条。

**测试**：给 `udpBypassGuard` 加单测（可注入 `now`）：
- `EHOSTUNREACH` 连续 10 次：不触发。
- `EACCES` 连续 3 次：触发，`IsSuppressed() == true`。
- 中间夹一次成功发送：计数清零。
- `CheckBlackhole`：绑定 12 秒、3 次 probe、0 次接收时触发；有 1 次接收时不触发。

---

## R2-3.【中】Windows 驱动描述子串过宽

**位置**：`tun_bypass_windows.go:42-68` `winVirtualDescSubstrings`，尤其 `"virtual"`（L50）、`"vbox"`（L49）。

**问题**：判为虚拟就有可能导致误绕过（见 R2-1），所以误判为虚拟的代价比漏判高。`"virtual"` 这类泛词可能命中部分厂商物理网卡驱动描述或第三方虚拟化以外的软件。

**修复方案**：只保留明确的产品 / 驱动关键字：
- `wintun`、`tap-windows`、`openvpn`、`hyper-v`、`vmware`、`virtualbox`、`wireguard`、`tailscale`、`zerotier`、`npcap`、`loopback`、`bluetooth`、`pseudo-interface`、`km-test`、`wi-fi direct virtual`
- 代理产品名：`clash`、`mihomo`、`flclash`、`sing-box`、`singbox`、`nekoray`、`nekobox`、`hiddify`、`v2ray`
- R2-1 中列出的 VPN 型 `wan miniport (...)`

删除泛词 `"virtual"`、`"vbox"`；`virtualbox` 已覆盖 VirtualBox。IfType 规则保留（非 6 / 71 / 23-PPPoE / 243 / 244 判虚拟），它本身已能识别绝大多数 TUN（Wintun 的 IfType 为 53 `PROP_VIRTUAL`）。

---

## R2-4.【低】三个小问题

1. **刷新频率**：`magicsock.go:344` `bypassRefreshLoop` 从 10s 改成了 5s。macOS 每次刷新会起 2 个 `netstat` 进程（缓存 4s），每分钟约 24 次。
   - 建议：路由刷新保持 10s。黑洞检查 `CheckBlackhole` 可以独立用 5s ticker，或在同一个 5s ticker 里每两次才刷新一次路由。
2. **网络变化重置熔断过于频繁**：`daemon.go:1943` 每次 `HandleNetworkChanged` 都调用 `ResetBypassSuppression()`。Windows 上 Hyper-V / WSL 网卡频繁增减会反复触发，strict_route 下每次重置都会再断约 12 秒 P2P。
   - 建议：只有在路由快照的关键特征（物理默认网卡集合、是否存在代理 TUN 及其网卡名）真的变化时才重置；或给重置加最小间隔（如 60 秒）。
3. **GetBestRoute2 缓冲区对齐**：`tun_bypass_windows.go:496-510` 的 `dst` / `bestSrc` 是 `[28]byte`，没有 4 字节对齐（SOCKADDR_INET 要求 4 字节对齐）。x64 / arm64 实际可用，但建议声明成带 `uint32` 字段的结构体或 `[7]uint32` 再转换，保证对齐。

---

## 第二轮验收

在第一轮验收要求基础上增加：

1. 上述新增单测在 macOS `go test ./netd/` 中通过；`GOOS=windows go test -c ./netd/` 编译通过；`GOOS=ios` 仍使用 `tun_bypass_other.go`。
2. Windows 实机新增场景：
   - **PPPoE 拨号、不开代理**：`hasProxyTUN`（或等效日志）为 false，不绑定任何 socket，SSH / Mesh 连接无额外延迟。
   - **PPPoE 拨号 + Clash TUN**：绕过时绑到 PPPoE 网卡，而不是以太网。
   - **纯 IPv4 网络 + 对端有 IPv6 候选**：日志中不出现「TUN bypass auto-disabled」。
3. macOS 回归：开启代理 TUN 时 `203.0.113.10` / `1.1.1.1` 仍判定为绕过，`192.168.x` / `100.64.x` 仍走系统路由（`660df7a` 上已验证为此结果）。
