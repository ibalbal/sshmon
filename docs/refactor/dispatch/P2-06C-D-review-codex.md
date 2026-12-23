# 审查：06C-D iOS / iPadOS 集成（只读，只报 P0 / P1，≤ 10 行，节省额度）
工作区 /Users/y/data/ios/sshmon-wt/p2-06c-d，改动为未提交 diff（git diff HEAD，新文件已 add -N）。卡：docs/refactor/cards/P2-06C-D.md，以及 P2-06C.md 末尾两段「06C-D 必做项」。报告：docs/refactor/phase-2-evidence/p2-06c-d.md。
项目目标：iOS 终端整体换到共享内核 TerminalSessionCore，由它做单一所有者；静默冷恢复；可信身份只认本次启动后经实时验证的登录；确认类动作（⌘W / 结束进程 / 批注 / AIOps 投递）在弹出确认时绑定目标；零假按钮；不打补丁（不允许为单个场景加分支、新旧并存、吞错）。
分级：P0 = 安全、数据丢失、内容送错对象；P1 = 用户可见的功能失败；理论竞态一律降为 P2，不报。
重点查：AuthStore.isSessionLiveVerified 是否有路径让缓存的凭据被当成已验证；冷恢复是否会在账号或主机未验证时显示内容；确认绑定是否在弹出时就取得身份；isAppActive 改为 != .background 是否会在后台继续提交 GPU；test-all 新增的 ios-tests 步骤在缺少模拟器时是否判 FAIL 而非跳过；是否有吞错或打补丁的写法。Claude 初判 APPROVE。
