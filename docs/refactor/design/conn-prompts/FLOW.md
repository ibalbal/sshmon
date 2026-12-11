# P1-05 5e · 认证提示与拒绝界面

## 用户目标和入口

连到指定主机时，用户能分辨自己正在验证哪台主机、为什么要操作，以及操作会保存什么。终端、文件、Fleet 和端口转发共用该主机已经认证的 SSH 连接（Q47）。同一主机身份只占一个待处理位置。验证指纹之后，主机可能继续要求密码或验证码，它们是同一次认证的后续步骤。标题始终用账号和主机标识，例如「连接 deploy@prod-1」。

| 场合 | macOS | iPhone |
| --- | --- | --- |
| 刚点了连接 | 队首是当前操作的请求时，在当前窗口用原生 sheet 处理。 | 用当前页面的单个原生 sheet。认证用大尺寸，较短错误从中尺寸开始，可拉高。辅助功能字号直接使用大尺寸。 |
| Fleet 等后台请求 | 工作台工具栏出现「需要你」图标、文字和计数，侧栏同时标出对应主机。用户选择工具栏标记才打开队首请求。 | 当前页顶部出现同一标记。点开会在页面内展开等待主机列表，选「处理下一台主机」才打开 sheet。 |
| 多台主机等待 | 同一时间展示一台主机，表单内写「还有 N 台主机在等」。同一快照中新出现的提示按 ID 稳定排序，因为字典无先后信息。 | 同样按收到的顺序处理。后台队首需要经用户再次选择，其他请求不会自行打开。 |
| 请求消失 | 已答、超时、取消和完整快照替换都会更新等待队列；已打开的失效表单自动收起，表单草稿随之清除。 | 同样关闭。仍等待的主机保有标记。 |

带窗口上下文的 macOS sheet 让用户在空间上知道认证从哪里来，桌面其他窗口仍可工作。iPhone 的后台入口保留终端上下文，用户可先查看主机列表再决定何时切换到认证。后台到达事件只改变标记和行，当前终端继续接收键盘输入。预览的菜单可切换所有假数据场景，中英文可切换；「模拟新快照」演示正在处理的提示自动关闭、后面两台主机继续等待。

## 主路径和异常

1. 用户请求连接或从「需要你」进入队首。首次指纹确认显示算法和完整指纹，用户与管理员提供的指纹核对后，选择「信任并连接」或「取消」。经跳板时，标题仍显示目的主机，第二行标出第几跳和跳板账号。跳数从 1 开始。
2. 指纹变化同时展示旧、新指纹及各自算法，足够宽时并排，窄屏和较大文字时上下排列。正文说明主机冒充风险。「核对并准备替换…」打开同一 sheet 内的二次确认，最后一步用「替换并信任」。指纹吊销是 Q3/Q12 的 `hostKeyRevoked` 失败界面，用户可取消，界面说明吊销并将信任操作置灰。它没有可被接受的提示 ID。
3. 密码、密钥口令、验证码均遮挡输入。多问题验证按服务端顺序排列，`echo=false` 遮挡输入，`echo=true` 显示文字。外部签名显示设备操作和等待状态，提供取消。设备等待与队列都采用事件呈现。
4. 完成或取消后等待提示从事件状态中移除。样例按钮只更新假数据。未来阶段中，`AirTTYPromptAnswer` 的 `answers` 保留问题顺序，取消携带 `reason: .cancelled`。跨设备应答、快照替换和链接变化只用事件归约，提示移除后不会继续使用旧应答。
5. 用户主动打开功能时遇到 Q36 拒绝，弹窗显示原因、可行的后续处理和「关闭」。`revoked`、`expired` 有结构化时间时显示时间；未知类型按 `notPermitted` 处理。后台失败留在原功能及「需要你」入口，等用户主动查看。
6. 途中被拒在原处出现横幅，并停止这项功能的输入或操作。终端保留输出，SFTP 保留目录和未完成传输，Fleet 显示最近一次采样并明确标记过期。五类拒绝都终止该流的自动重试。按 Q41，终端和 Fleet 使用流终态，SFTP 裸字节流使用该会话在事件库的终态。
7. 重连时在主机标题下显示「正在重新连接…」、等待时长和「立即重连」，并显示输入排队字节数。到 64 KiB 时暂停接收更多输入。Q40 只有原托管 PTY 确认续上、ID 相同，才按原顺序送出。打开新终端会话时丢弃排队内容，在底部告知「断线期间输入的内容未发送」。输入队列里的内容不会用于认证。Q44 中连接服务中断时显示独立状态，保留终端输出并等待自动续接。
8. `authFailed` 表示主机拒绝了凭据，引导检查主机登录设置。`authRequired` 表示当前位置无法交互，从「打开主机」进入可操作的上下文。两种失败均由用户决定是否重新开始连接。

| 其他状态 | 反馈和恢复 |
| --- | --- |
| 空 | 在连接请求页显示「没有待处理的认证请求」。工作台无计数标记。 |
| 加载 | 「正在检查认证请求…」显示在连接请求页。完整快照提交后更新。与连接服务失去联系时暂停展示旧请求。 |
| 离线 | 保留工作台，显示「当前离线」和检查网络的说明。正在使用的终端在适用时走 Q40/Q44 的恢复状态。 |
| 指纹缺失 | 显示「无法获取」并置灰替换操作。保留取消，指引用户请管理员确认身份。 |

## 键盘、触控与存储

- macOS 用 Tab 移动焦点，Return 确认普通操作，多字段先移动到下一项；Esc 取消。替换指纹最后一步无 Return 默认动作，需明确点按，或将焦点移到破坏性按钮再按空格。macOS 当前原型工具栏按钮可用键盘焦点操作，最终菜单栏和命令面板入口待接线时纳入。
- iPhone 表单字段按顺序显示系统键盘的「下一项」和「完成」。填完后「完成」提交表单。长内容可滚动，取消和主要动作保留在表单上、下边缘。下滑关闭原生 sheet 等同于取消，尚未处理的其他主机仍在队列。
- 密码表单的「记住并存入钥匙串」默认关闭。用户主动打开后，仅在主机确认登录成功时写入该主机的钥匙串凭据（Q20）。取消或登录失败时清除草稿。设备不可用时保留置灰开关和原因。口令、验证码和多问题验证同样显示置灰开关及各自原因；外部签名没有需要保存的输入。首次接受指纹和明确替换都写入信任库，无额外记住开关。
- SwiftUI 原型只用假数据，密码、问题答案和指纹应答仅存在于本地预览状态内。

## 快照索引与复跑

每个场景目录有八张 PNG，文件名由 `macos` 或 `iphone` 加 `light-default`、`dark-default`、`light-large`、`dark-large` 组成。英文为随仓库提交的矩阵。iPhone 大字号为 SwiftUI `.accessibility1`，macOS 用 `.accessibility2` 对应等效的 1.55 倍字号。macOS 为 990 × 640 pt，iPhone 为 402 × 852 pt，PNG 分别为 1× 和 2×。

| 目录 | 场景 |
| --- | --- |
| [host-key](host-key/) | 首次确认、第二跳、指纹变化、替换确认、吊销 |
| [credentials](credentials/) | 密码、钥匙串不可用、密钥口令、验证码、多问题、外部签名 |
| [queue](queue/) | 前台队列、后台标记、主机列表、主动进入、快照撤下当前提示 |
| [denied](denied/) | 五类原因，每类都有开流弹窗和终端、SFTP、Fleet 横幅 |
| [reconnect](reconnect/) | 等待续接、输入队列已满、连接服务重启、新会话、两类认证错误 |
| [availability](availability/) | 空、加载、离线 |

交互在 macOS 与 iOS 的 Xcode `Connection Prompt Gallery` Preview 中运行原生 sheet。PNG 由同一套 SwiftUI 内容在本地原生 AppKit、UIKit 宿主中呈现，使用可复现的工作台和模态位置，便于逐项对比。先完成直装 Debug 与 iOS 模拟器 Debug 构建，再使用 [快照导出脚本](../../../../App/Tests/Prototypes/export-conn-prompt-snapshots.sh)。传入已启动的 iPhone 模拟器 UDID，可选第二个参数指定输出目录，第三个参数 `chinese` 可生成中文矩阵。脚本检查尺寸、非空渲染、四种变体有差异及双平台场景齐全。

## 中英文案

### 认证

| 中文 | English |
| --- | --- |
| 连接 {主机账号} | Connect to {主机账号} |
| 第 {N} 跳 · {跳板账号} | Jump host {N} · {跳板账号} |
| 还有 {N} 台主机在等 | 1 other host waiting / {N} other hosts waiting |
| 主机指纹已吊销 | Host Fingerprint Revoked |
| 此主机密钥已吊销。请联系服务器管理员更换密钥。 | This host key was revoked. Ask the server administrator for a replacement key. |
| 核对主机指纹 | Verify Host Fingerprint |
| 请与服务器管理员核对指纹。信任后，指纹会写入信任库，供以后连接时验证。 | Compare this fingerprint with one from the server administrator. Trusting it saves the fingerprint for future connections. |
| 主机指纹 | Host Fingerprint |
| 在设备上确认 | Confirm on Your Device |
| 请在设备上确认签名请求。使用安全密钥时，请按设备提示轻触密钥。 | Confirm the signing request on your device. If you’re using a security key, touch it when prompted. |
| 正在等待设备确认… | Waiting for your device… |
| 替换主机指纹？ | Replace Host Fingerprint? |
| 主机指纹已变化 | Host Fingerprint Changed |
| 请与管理员核对新指纹，再替换已保存的指纹。 | Verify the new fingerprint with the administrator before replacing the saved one. |
| 可能有人在冒充这台主机。请与管理员核对新指纹。 | Someone could be impersonating this host. Verify the new fingerprint with the administrator. |
| 缺少可核对的指纹。请联系服务器管理员验证主机身份。 | One of the fingerprints is unavailable. Ask the server administrator to verify the host. |
| 已保存指纹 | Saved Fingerprint |
| 新指纹 | New Fingerprint |
| 无法获取 | Unavailable |
| 请输入这台主机的密码。 | Enter the password for this host. |
| 请输入口令以解锁你的 SSH 密钥。 | Enter the passphrase to unlock your SSH key. |
| 请输入验证器当前显示的验证码。 | Enter the current code from your authenticator. |
| 记住并存入钥匙串 | Remember in Keychain |
| 主机密码 | Host Password |
| SSH 密钥口令 | SSH Key Passphrase |
| 一次性验证码 | One-Time Code |
| 验证问题 | Verification Questions |
| 密码 | Password |
| 密钥口令 | Passphrase |
| 验证码 | Verification Code |
| 保存密码，供以后连接这台主机时使用。 | Save this password for future connections to this host. |
| 此设备目前无法使用钥匙串。 | Keychain is unavailable on this device. |
| AirTTY 不保存密钥口令。 | AirTTY doesn’t save key passphrases. |
| 此验证码只能使用一次。 | This code can be used only once. |
| 每次连接时，需要回答的问题及答案可能不同。 | Answers can change with each connection. |
| 取消 | Cancel |
| 信任并连接 | Trust and Connect |
| 替换并信任 | Replace and Trust |
| 核对并准备替换… | Review Replacement… |
| 继续 | Continue |
| 账号名称 | Account name |
| 验证码 | Verification code |
| 请触碰安全密钥以确认身份。 | Touch your security key to confirm your identity. |

### 拒绝

| 中文 | English |
| --- | --- |
| 访问被拒绝 | Access Denied |
| 对方设备未授权你访问此功能。 | This device hasn’t given you access. |
| 访问权限已被对方撤销（{时间}）。／访问权限已被对方撤销。 | Access was revoked ({time}). / Access was revoked. |
| 访问权限已于 {时间} 到期。／访问权限已到期。 | Access expired at {time}. / Access expired. |
| 此设备已从对方的网络中移除。 | This device was removed from the network. |
| 无法验证此设备的身份。 | This device couldn’t be verified. |
| 请联系对方设备的所有者申请访问。 | Ask the owner for access. |
| 请联系所有者续期。 | Ask the owner to renew your access. |
| 请联系网络所有者重新添加此设备。 | Ask the network owner to add this device again. |
| 请检查此设备当前登录的账户。 | Check which account is signed in on this device. |
| 终端访问已结束 | Terminal Access Ended |
| 已保留终端输出，无法继续输入。 | Output is preserved. Input is disabled. |
| 文件访问已结束 | File Access Ended |
| 传输已停止，请查看未完成的文件。 | Transfers stopped. Review unfinished files. |
| 监控访问已结束 | Monitoring Access Ended |
| 监控已停止更新，最后一次读数已过期。 | Updates stopped. The last readings are out of date. |
| 关闭 | Close |

### 连接与恢复

| 中文 | English |
| --- | --- |
| 需要你 · {N} | Needs You · {N} |
| 处理等待认证的主机 | Review Waiting Hosts |
| 等待认证的主机 | Waiting for Authentication |
| 处理下一台主机 | Review Next Host |
| 每次处理一台主机。 | Reviews one host at a time. |
| 显示等待认证的主机。 | Shows hosts waiting for authentication. |
| 需要你。 | Needs you. |
| 连接请求 | Connection Requests |
| 正在检查认证请求… | Checking for Requests… |
| 没有待处理的认证请求 | No Pending Requests |
| 需要你处理的主机会显示在这里。 | Hosts that need your attention will appear here. |
| 当前离线 | Offline |
| 请检查网络连接，再访问此主机。 | Check your network connection to reach this host. |
| 正在重新连接… | Reconnecting… |
| 已等待 {N} 秒 | Waiting for {N} s |
| 输入已排队 · {N} 字节 | Input Queued · {N} Bytes |
| 输入队列已满。重新连接前暂停接收新输入。 | The queue is full. New input won’t be accepted until you reconnect. |
| 立即重连 | Reconnect Now |
| 连接服务重启中… | Restarting Connection Service… |
| 终端将自动重新连接。 | Your terminal will reconnect automatically. |
| 已打开新的终端会话 | New Terminal Session |
| 断线期间输入的内容未发送。 | Input entered while disconnected wasn’t sent. |
| 请先查看新的终端会话，再重新输入命令。 | Review the new terminal before entering commands again. |
| 认证失败 | Authentication Failed |
| 主机未接受你的登录凭据。 | The host rejected your credentials. |
| 请检查此主机的登录设置，再重新连接。 | Check the host’s login settings before connecting again. |
| 需要认证 | Authentication Required |
| 此主机需要你在 AirTTY 中完成认证。 | This host needs you to authenticate in AirTTY. |
| 打开主机后可开始交互式连接。 | Open the host to start an interactive connection. |
| 打开主机 | Open Host |

### 预览环境

| 中文 | English |
| --- | --- |
| 主机／终端／文件／监控 | Hosts / Terminal / Files / Fleet |
| 终端输出。／终端输入 | Terminal output. / Terminal input |
| 未完成的传输 | Unfinished Transfer |
| 已传输 39% · 已停止 | 39% transferred · stopped |
| 传输在 39% 时停止。 | Transfer stopped at 39 percent. |
| 最后一次采样 · 09:41 · 已过期 | Last Sample · 09:41 · Out of Date |
| 内存／处理器 | Memory / Processors |
| 模拟新快照／场景 | Simulate a New Snapshot / Scene |

## 设计自查

### PLAN §5.2 七条主张

1. **终端是主角。** 后台需求只占工具栏与主机行的位置，终端保持原样继续工作。拒绝与恢复状态贴近当前会话。功能层用系统 sheet，终端内容层使用实色。
2. **一眼知道谁需要我。** 两端都用同一青色、同一图标和「需要你」文字。macOS 侧栏和 iPhone 展开的列表把标记落到具体主机。菜单栏、Dock 和锁屏归全局入口接线。
3. **审批是招牌时刻。** 指纹以完整、可选取的等宽字显示。替换单独确认，失效请求随事件消失。本卡处理的是 SSH 主机认证，命令审批的 Workspace、倒计时和 Watch 页面归其各自任务。
4. **路由可见、网络无感。** 经跳板时说明是哪一跳，恢复保留终端历史并明确输入结局。全局路由徽标由 P1-06 统一。
5. **监控是安静的伴生。** 后台 Fleet 认证只变更标记，采样停止时原位保留并标明过期。
6. **键盘优先、触控友好。** Return、Esc、Tab 和 iPhone「下一项／完成」都有明确落点。iPhone 按钮与输入区最少 44 pt，macOS 常规按钮最少 28 pt。最终菜单栏和命令面板属于正式接线。
7. **动效克制且有意义。** 使用原生 sheet 和等待进度，计数与状态变更无额外动效。关闭依据事件中的有效性。

### Apple Design 五维检查

**结论。** 原型自查 Critical 0、High 0。主机名、指纹对照与异常文案构成界面的阅读顺序。测试覆盖到本地假数据和原生宿主快照，真机 VoiceOver、系统键盘与多窗口焦点需要在阶段二真实接线后复验。

| 维度 | 自查 |
| --- | --- |
| 可访问性 | 状态同时有图标和文字，密码字段有读屏名称和持续标签。iPhone 控件最少 44 pt，macOS 主要按钮最少 28 pt。大字号支持换行、滚动和双列折成单列。置灰控件旁的理由可以正常阅读。 [Accessibility › Vision](../../../../.claude/skills/apple-design/references/hig/accessibility.md) · [Typography › Supporting Dynamic Type](../../../../.claude/skills/apple-design/references/hig/typography.md) |
| 平台惯例 | macOS 使用窗口 sheet，iPhone 使用单个带拖动指示器的原生 sheet，有显式取消。按钮为原生 SwiftUI 控件，长表单保持退出路径。 [Designing for macOS › Best practices](../../../../.claude/skills/apple-design/references/hig/designing-for-macos.md) · [Sheets › Best practices](../../../../.claude/skills/apple-design/references/hig/sheets.md) |
| 排版、颜色、材质 | 语义颜色承载正文，青色只标记待处理，状态同时有文本；颜色与字号变体与快照一起检查。指纹保留原始字符串，用等宽字体和自适应列分隔。 [Color › Inclusive color](../../../../.claude/skills/apple-design/references/hig/color.md) · [Layout › Adaptability](../../../../.claude/skills/apple-design/references/hig/layout.md) |
| 交互反馈 | 拒绝显示原因与下一步，途中终态留在原操作处。打开连接权限被拒才需要关闭弹窗。替换指纹独立确认，重连输入结果在终端可见。 [Feedback › Best practices](../../../../.claude/skills/apple-design/references/hig/feedback.md) · [Text fields › Best practices](../../../../.claude/skills/apple-design/references/hig/text-fields.md) |
| 文案 | 中英文以主机为主体，区分取消、信任并连接、替换并信任和关闭。提示使用账号和主机名，拒绝使用结构化原因，支持按本地时区格式化时间。 [Writing › Best practices](../../../../.claude/skills/apple-design/references/hig/writing.md) |

按原型色值计算，白色主要按钮文字和深蓝填充的对比度为 7.58:1。浅色「需要你」文字和底色为 7.16:1，深色为 10.51:1。禁用项的说明使用正文颜色。
