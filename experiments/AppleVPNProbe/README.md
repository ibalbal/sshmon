# Apple NetworkExtension 原生验证

> 当前路线状态：用户已改选 SSH 跳板与 SSHMon 网络节点共享网络；本目录仅保留 Apple VPN 验证记录，不再作为正式通道核心推进。新设计见 `../SSHNetworkChannels/README.md`。

独立的 macOS 15+ SwiftUI 验证 App，使用 Swift、NetworkExtension、Security 与 Network.framework，不依赖 Go 或第三方 VPN 引擎，也不接入正式 SSHMon 的页面或运行路径。

本轮验证 `NEVPNManager + NEVPNProtocolIPSec` 能否连接现有 Pi 对应的共享密钥/XAuth 网关，并检查与已有 VPN 的共存情况。Personal VPN 官方仅提供 IPsec / IKEv2，不提供 PPTP、L2TP，不能用本轮结果代表全部四种协议已支持。

## 当前证据

- SwiftPM 原生编译及 13 项测试通过（含账号覆盖和错误阶段脱敏）。
- 独立 Xcode target 无签名编译通过。
- 临时签名预检查 App 已实际运行：Pi 公共元数据、NEVPNManager 配置与网络基线可读。
- 已在 Xcode 确认现有开发者账户和证书；独立 target 配置了 Team、自动签名和 Personal VPN。
- 用户已明确授权通过 Xcode Run 创建/更新本测试 App 的 App ID、开发描述文件及签名配置。
- 开发者签名版本已实际启动：界面显示开发者签名已检测到、Personal VPN 权限已包含、系统 API 可读取配置，输入框已开放。
- 最后一次预检查检测到 1 个其他已连接 VPN。
- 首次人工连接尝试返回 NEVPNErrorDomain / 1（配置无效）。旧版未记录准确阶段，不能判断是保存还是启动失败，也不能归因为密码错误。新版已补充阶段诊断。
- 用户确认：关闭 Shadowrocket 后，验证器的原生 IPsec 可以连接；此前严格路由保护随后停止了该测试连接。这证明网关和认证至少在该场景可用。
- 2026-11-18 共存复测：用户先连接 Shadowrocket，验证器基线检测到 1 个其他 VPN。沿用测试配置的钥匙串引用，将本次网关改为用户提供的真实 IPv4；没有改动 Pi、Shadowrocket 或系统 DNS 配置。
- Console 系统日志确认连接使用真实 IPv4，启动 IKE Phase 1，约 0.3 秒内返回 `IKE Error 65535 (0xffff) Unknown error`，随后断开；本次共存测试未通过。此错误不能直接归因为密码、路由或某个客户端，也不能推广成所有 NetworkExtension 类型均不支持共存。
- 快速失败短于 1 秒轮询间隔，旧观察逻辑漏掉中间状态并留下“正在协商”提示。现已补充通知时状态捕获（只处理本 App 连接）和明确的超时结果；修正版已通过编译及 11 项测试并启动签名应用，快速失败诊断的真实复测待进行。
- Xcode 运行日志另有 `SecKeychainItemCopyContent` 提示钥匙串项已无效。测试仍存在“保存的凭据引用可能不可用”这一干扰因素；不能仅凭上述 IKE 失败认定 Shadowrocket 冲突。下一步需用户在本机重新输入测试凭据，再以相同真实 IP 做对照。
- 随后用户在本机重新填写凭据并点击连接：验证器实际记录 `IPsec 已连接`，同时原有 VPN 仍有 1 个处于已连接状态。固定真实 IPv4 的该次组合已证明“两个连接状态同时在线”，此前 IKE 失败不应作为不可共存的结论。
- 本次只记录到系统 DNS 状态变化，没有记录 IPv4 默认路由变化；仍未证明各应用流量互不影响。未填写 SSH 目标，因此该次尚未执行内网 SSH 检查。
- 新版状态通知已在真实建连时记录到“连接中→已连接”；快速失败场景仍需单独复测。
- 再次沿用刚保存的测试凭据建连成功，验证器再次记录原有 VPN 同时有 1 个连接在线。对既有目标 `10.10.3.2:22` 进行了只读 SSH identification 探测，10 秒内未收到有效 SSH 标识；不能将 VPN 建连成功等同于内网 SSH 已通。
- 命令行补查目的路由被本会话沙箱拒绝（`route: socket: Operation not permitted`），没有通过其他方式绕过该限制。未据此推断目的流量走哪条接口。
- 用户确认 `10.10.3.2:22` 和 `10.10.1.2:22` 均为正确内网目标。对第二个地址的旧版 SSH 探测同样超时。
- 已补充 TCP/SSH 分层诊断、脱敏网络错误码及探测请求标识隔离，避免上次请求的迟到回调影响下一次探测；编译和 11 项测试通过，签名版已实际运行。SSH 失败同时更新界面诊断，不再保留“正在协商”。
- 详细版实测：IPsec 成功连接、原有 VPN 仍有 1 个在线；`10.10.1.2:22` 在 10 秒内未建立 TCP 连接，尚未进入 SSH identification 阶段。不能将此现象归为终端显示或 SSH 登录认证错误。
- 用户要求直接指定本次 VPN 测 SSH 后，已新增严格绑定版：连接前后比较虚拟 IPv4 接口，只有唯一新增接口时才进行探测；为 Socket 设置并读取核对 `IP_BOUND_IF`，不回退到默认网络。TCP 成功后还需核对源地址再读取 SSH 标识。
- 严格绑定版真实结果：连接前已有 `utun4`（198.18.0.1），本次 IPsec 新增 `utun5`（索引 26，IPv4 为 10.10.10.1）。两台目标 `10.10.3.2:22` 和 `10.10.1.2:22` 均成功设置并核实绑定 `utun5`，随后 `connect` 返回 `POSIX / 51`（ENETUNREACH，网络不可达）。没有建立 TCP，也没有读取到 SSH 标识。
- 这一结果说明本次指定接口的连接没有取得可用网络路径，不能解释为已绕过所有系统策略，也不能仅凭错误码确定是缺少 scoped route、网关下发路由还是其他策略因素。接口归属采用本次建连前后的唯一增量识别，尚未实现通用 VPN 配置 UUID 到接口的映射。
- 编译、签名启动及 13 项测试通过，新增测试覆盖拒绝误选已有 VPN、接口增量歧义和多目标输入校验。未改变其他 VPN、系统路由或系统 DNS 配置。
- 随后用户关闭 Shadowrocket 并用相同目标重试。最新实际日志记录：原有 VPN 已连接数为 0，IPv4 默认路由与 DNS 均变化；本次 IPsec 接口为 `utun4`（索引 22，IPv4 10.10.10.1）。两台目标均核实 `IP_BOUND_IF` 后 TCP 连接成功，且 Socket 源地址与 VPN 地址一致。
- 两台 TCP 成功后均未在探测窗口内收到 SSH 服务标识。当前已证明 Shadowrocket 关闭时内网 TCP 可达，尚未证明 SSH 协议握手或登录成功。当前探测器仅被动读取服务 identification，未发送客户端 SSH 标识；不能将此超时直接归为服务端 SSH 故障。
- 对照证据支持：当前组合下，Shadowrocket 开关与指定 VPN 接口的内网 TCP 可达性存在明确差异；具体是路由安装、接口作用域还是其他系统策略，仍待诊断，不能仅凭这些日志断言全部流量被 Shadowrocket 转发。
- 内网 TCP 在关闭其他 VPN 时已通过；SSH identification、登录和流量互不影响仍未通过。

命令行受限进程曾返回 No Accounts / No profiles，而 Xcode GUI 中实际存在已登录账户和可用开发证书。这个错误不应被解释成用户没有开发者账号或 Apple 不支持 IPsec。

## 打开与运行

打开 `AppleVPNProbe.xcodeproj`，选择 AppleVPNProbe scheme、My Mac，点击 Run。已准备的 Personal VPN entitlement 为 `com.apple.developer.networking.vpn.api = [allow-vpn]`。本机 Team 存于未纳入版本控制的 Local.xcconfig。

本次实际运行的签名测试 App 使用 Xcode DerivedData 中的 Debug 产品；项目根目录 `build/SSHMon Apple VPN Probe.app` 已同步为当前严格绑定探测版。`build/SSHMon Apple VPN Preflight.app` 是只读预检查版，没有连接权限；它不用于输入密码和真实建连。

在签名版中：

1. 确认签名、Personal VPN 和 API 均通过。
2. VPN 账号默认从 Pi 读取并显示，可修改；VPN 密码就是 XAuth 密码，IPsec 共享密钥是另一项凭据。
3. 如网关被 Fake-IP DNS 解析，可填写“真实网关 IPv4”；只改验证器自有配置的连接地址，原来的身份字段与钥匙串引用保留。该输入拒绝 198.18.0.0/15。已保存测试配置可使用“重试上次连接”，无需重新输入凭据。首次连接时，在本机填写账号、VPN 密码和共享密钥，点击“连接并验证”，由用户确认系统 VPN/钥匙串授权。可展开 SSH 检查，填写最多两个服务器 IPv4，用英文逗号分隔；留空则仅验证 VPN，不声明 SSH 已通。
4. 查看结果。需要其他 VPN 已先连接，才能观察并行场景；没有其他 VPN 时不声明并行验证通过。
5. 测试结束先断开，确认系统状态已断开后点击“清理测试配置”。只删除专用测试配置和验证器自己的钥匙串项，不操作 Pi 或其他客户端的配置。

程序不自动连接、不自动填写系统钥匙串中的 Pi 凭据，不接受密码命令参数。测试凭据经 Security 保存为本验证器独立服务的钥匙串项，再将 persistent reference 交给 Apple API。日志不包含密码、共享密钥、钥匙串引用或 NSError.userInfo。

## 实际验证边界

- 创建独立 Personal VPN 配置，名称为 `SSHMon · Apple IPsec 验证`。不覆盖原有 Pi，不调用其他 VPN 的启停。
- 关闭 includeAllNetworks 和 enforceRoutes 不等于私有网络隔离。服务器与系统仍可能安装路由和 DNS。
- 连接前后比较 IPv4 默认网关/接口、系统 DNS 指纹、原有已连接 VPN 的状态。共存观察模式仅记录默认路由和 DNS 的变化；原有 VPN 断开或无法取得完整基线时停止本次测试。路由变化不会被自动判定为完全隔离通过。
- 连接窗口最长 45 秒，结束时请求停止自身通道。
- SSH 检查只读取 TCP 服务 identification，不登录、不验证主机密钥、不执行命令。旧实验版使用系统选择的路径；当前绑定版使用本次新增的虚拟接口及 `IP_BOUND_IF`，无法唯一识别接口或绑定失败则停止，不回退默认网络。接口绑定仍受系统路由、NECP 和其他网络策略约束，不能替代对完整隔离的验证。
- 当前基线不覆盖 IPv6 路由、所有目的网段、代理规则及所有第三方强制策略，不能据此宣称与任意 VPN 完全互不影响。
- 本轮没有实现多条 Personal VPN 通道同时工作；NEVPNManager 单例测试也不能当作多通道验收。
- Apple 明确规定系统同时只能启用一个 Personal VPN 配置，另一个启用会禁用前者。这不等于断言所有自定义 Packet Tunnel 都无法共存；当前继续按用户要求实测一个 Apple IPsec 通道与现有 Shadowrocket 的组合，不将结果推广到多个 Personal VPN。
- 若 App 异常退出，测试配置和钥匙串项可能仍在；再次打开可先断开并清理专用测试配置。

签名权限通过、VPN 连接成功、SSH 服务可达、并行隔离通过是四项不同结论，需分别记录。

## 构建与测试

在此目录：

```sh
python3 prepare-project.py
CLANG_MODULE_CACHE_PATH="$PWD/../../.build/apple-vpn-module-cache" \
SWIFTPM_MODULECACHE_OVERRIDE="$PWD/../../.build/apple-vpn-module-cache" \
swift test --disable-sandbox --scratch-path ../../.build/apple-vpn-spm --cache-path ../../.build/cache
bash build-preflight.sh
```

prepare-project.py 不创建账号、证书或开发描述文件。正式开发签名通过 Xcode 在已授权的开发团队下进行，预检查脚本仅使用 ad-hoc 签名，未伪造受限 entitlement。

## 官方资料

- Personal VPN：<https://developer.apple.com/documentation/networkextension/personal-vpn>
- NEVPNManager：<https://developer.apple.com/documentation/networkextension/nevpnmanager>
- Personal VPN entitlement：<https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.vpn.api>
- Personal VPN 单实例限制：<https://developer.apple.com/documentation/networkextension/nevpnmanager/isenabled>
- Apple 关于系统路由、enforceRoutes 和 includeAllNetworks 的说明：<https://developer.apple.com/videos/play/wwdc2025/234/>


## 正式通道核心的硬性要求（原生验证器不满足）

用户明确要求多条 VPN 通道同时在线，单通道切换不满足产品需求。当前 NEVPNManager 验证器仅用于检查 Apple 系统 IPsec 的建连、共存和可达性，不能直接升级为正式多通道核心。

应用内部通道方案必须具备：

- 多个独立 VPN 会话并发；每条通道绑定多台服务器。
- 不同通道可以使用完全相同的服务器 IP/端口，拨号身份必须包含 channelID，不能按目的 IP 建全局唯一映射。
- 每通道隔离 VPN 认证、分配地址、路由选择、DNS、TCP 状态、重连和关闭生命周期；具体协议库及隔离方式尚未定案和实测。
- 一条通道断开或重连不会停止另一条通道；监控和终端仍使用各自独立的 SSH 连接，共享所属通道的 VPN 传输。
- 浏览器扩展能力采用按通道区分的本地代理或映射，避免相同内网地址在浏览器入口中歧义。
- 在 Shadowrocket 保持原配置的情况下验证外层 VPN 传输与各通道内网访问；不能用多个配置文件或多个系统虚拟网卡代替并发隔离验收。

下一阶段核心验收应优先验证两条 VPN 同时建立、重叠内网地址按通道正确访问及独立断开，并明确区分设计目标和已验证能力。目前未完成应用内多 VPN 的真实互通验证。
